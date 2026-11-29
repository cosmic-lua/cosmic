--- @public
--- The Messages API as a [`cosmic.agent.provider`]: the provider `cosmic
--- agent` uses unless `--provider` says another. A request asks the API
--- (beta headers) to fall back to another model where one refuses, to
--- say why the cache missed, and to compact a long conversation.

local Json = require("cosmic.json")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.agent.stream")

local record Anthropic
  --- The Messages API.
  provider: Provider
end

local VERSION <const> = "2026-10-21"
local BETAS <const> = "server-side-fallback-2026-07-01,cache-diagnosis-2026-04-07,compact-2026-01-12"

local function body(input: Provider.Input): {string: Json.Value}
  local out: mut {string: Json.Value} = {
    model = input.model,
    max_tokens = input.max_tokens,
    tools = input.tools,
    messages = Json.array(input.messages),
    stream = input.stream,
    thinking = { type = "adaptive" },
    output_config = { effort = input.effort },
    cache_control = { type = "ephemeral" },
    -- Each model falls back to another on the server where it refuses
    -- and the server has one for it.
    fallbacks = "default",
    -- Past 150k tokens of input, the server sums up what came before (a
    -- compaction block), and later requests are read from there on.
    context_management = { edits = Json.array({ { type = "compact_20260112" } }) },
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

local function headers(signed: {string: string}): {string: string}
  local h: mut {string: string} = { ["content-type"] = "application/json", ["anthropic-version"] = VERSION }
  for k, v in pairs(signed) do
    h[k] = v
  end
  local more = signed["anthropic-beta"]
  h["anthropic-beta"] = if more ~= nil then BETAS .. "," .. more else BETAS end
  return h
end

Anthropic.provider = {
  name = "anthropic",
  base_url = "https://api.anthropic.com",
  path = "/v1/messages",
  betas = BETAS,
  warms = true,
  diagnoses = true,
  reports_cost = false,
  takes_audio = false,
  headers = headers,
  body = body,
  message = function(read: Stream.Read, delta?: function(piece: Stream.Piece)): {string: Json.Value}?, string
    return Stream.message(read, delta)
  end,
  explain = function(status: integer, said: string): string
    return "HTTP " .. tostring(status) .. ": " .. said
  end,
}

return Anthropic
