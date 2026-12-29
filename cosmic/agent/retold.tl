--- The conversation of an agent, for a program that keeps its own one and is told only what is new, such as the Claude
--- Code of [`cosmic.agent.claude_code`] and the Antigravity of [`cosmic.agent.antigravity`].

local Compaction = require("cosmic.agent.compaction")
local Json = require("cosmic.json")

local type Object = {string: Json.Value}

local record Retold
  --- A JSON object.
  type Object = Object
end

--- Returns `v` as an object, or an empty one if it is of another kind.
function Retold.object(v?: Json.Value): Object
  return Json.object_of(v) or {}
end

--- Returns a copy of `from`.
function Retold.copy(from: Object): mut {string: Json.Value}
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(from) do
    out[k] = v
  end
  return out
end

--- Returns the content of `message` as a list of blocks.
function Retold.blocks_of(message: Object): {Json.Value}
  local content = message["content"]
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- Returns `block` as words, for a model that did not see it.
function Retold.words_of(block: Object): string
  local kind = block["type"]
  local function text(v?: Json.Value): string
    if v is string then return v end
    local out: mut {string} = {}
    for _, one in ipairs(Json.array_of(v) or {}) do
      out[#out + 1] = Retold.words_of(Retold.object(one))
    end
    return table.concat(out, "\n")
  end
  if kind == "text" then return Json.string_of(block["text"]) or "" end
  if kind == "compaction" then
    return Compaction.SUMMED_UP .. (Json.string_of(block["content"]) or "")
  end
  if kind == "tool_use" then
    return "[called " .. (Json.string_of(block["name"]) or "") .. ": " .. assert(Json.encode(Retold.object(block["input"]))) .. "]"
  end
  if kind == "tool_result" then return "[result: " .. text(block["content"]) .. "]" end
  if kind == "thinking" or kind == "redacted_thinking" then return "" end
  return "[" .. tostring(kind) .. "]"
end

--- Returns the content of one message that says `messages`. From the first message of a model on, they are words,
--- except for the last one of the user.
function Retold.content_of(messages: {Json.Value}): {Json.Value}
  local out: mut {Json.Value} = {}
  local told: mut {string} = {}
  for i, item in ipairs(messages) do
    local message = Retold.object(item)
    local blocks = Retold.blocks_of(message)
    local answers = false
    for _, block in ipairs(blocks) do
      if Retold.object(block)["type"] == "tool_result" then answers = true end
    end
    if #told > 0 or message["role"] == "assistant" then
      if i == #messages and not answers then
        out[#out + 1] = { type = "text", text = "<conversation_until_now>\n" .. table.concat(told, "\n\n") .. "\n</conversation_until_now>" }
        told = {}
      else
        for _, block in ipairs(blocks) do
          local words = Retold.words_of(Retold.object(block))
          local line = (Json.string_of(message["role"]) or "") .. ": " .. words
          if words ~= "" then told[#told + 1] = line end
        end
        continue
      end
    end
    table.move(blocks, 1, #blocks, #out + 1, out)
  end
  if #told > 0 then
    out[#out + 1] = { type = "text", text = "<conversation_until_now>\n" .. table.concat(told, "\n\n") ..
        "\n</conversation_until_now>\n\nGo on from there." }
  end
  return out
end

--- Returns the result of a tool in the form of MCP, from a block `tool_result`.
function Retold.result_of(block: Object): Object
  local out: mut {Json.Value} = {}
  for _, item in ipairs(Retold.blocks_of(block)) do
    local one = Retold.object(item)
    local source = Retold.object(one["source"])
    out[#out + 1] = if one["type"] == "image" then { type = "image", data = Json.string_of(source["data"]) or "", mimeType = Json.string_of(source["media_type"]) or "" }
      else one end
  end
  return { content = Json.array(out), isError = block["is_error"] == true }
end

--- Returns what the program `name` kept with its last message in `messages` (in `reasoning_details`), or nil if it has
--- none there, and the messages after that one.
function Retold.since(messages: {Json.Value}, name: string): (Object?, {Json.Value})
  for i = #messages, 1, -1 do
    local message = Retold.object(messages[i])
    local kept = Json.object_of(Retold.object(message["reasoning_details"])[name])
    if message["role"] == "assistant" and kept ~= nil then
      local after: mut {Json.Value} = {}
      for at = i + 1, #messages do
        after[#after + 1] = messages[at]!
      end
      return kept, after
    end
  end
  return nil, messages
end

return Retold
