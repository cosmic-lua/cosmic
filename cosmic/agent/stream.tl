--- @public
--- A streamed reply of the Messages API (`"stream": true`), read as
--- server-sent events and put back together as the message the API
--- sends without a stream: its content blocks whole, a tool call's
--- input decoded, the usage of its start and its end in one.
---
---     local message, why = Stream.message(read, function(piece) first = Clock.now_ns() end)

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sse = require("cosmic.web.sse")

local record Stream
  --- Reads the next bytes of the stream: nil and "" at its end, nil and
  --- why where it failed.
  type Read = function(): string?, string

  --- One piece of a content block as it streams in.
  record Piece
    --- The index of the block it belongs to.
    index: integer
    --- The API's type of the piece, such as "text_delta", "input_json_delta" or "thinking_delta".
    kind: string
    --- The words of a "text_delta"; nil for any other piece.
    text?: string
  end
end

--- A copy of `v`, an object, that may be changed; empty where `v` is none.
local function copy(v?: Json.Value): mut {string: Json.Value}
  local out: mut {string: Json.Value} = {}
  local from, _ = Json.to_object(v)
  for k, x in pairs(from or {}) do
    out[k] = x
  end
  return out
end

--- The message streamed by `read`, or nil and why. `delta` is told of
--- each piece of content ([`Stream.Piece`]) as it comes, the first of them first.
function Stream.message(read: Stream.Read, delta?: function(piece: Stream.Piece)): {string: Json.Value}?, string
  local message: mut {string: Json.Value} = {}
  local usage: mut {string: Json.Value} = {}
  local blocks: mut {integer: mut {string: Json.Value}} = {}
  local partial: mut {integer: string} = {}
  local last = -1
  local started, stopped = false, false

  --- Acts on one event's data: false and why where the stream says it failed.
  local function act(data: string): boolean, string
    local event, bad = Json.decode_object(data, { null_value = Json.null })
    if event == nil then return false, "a streamed event is not JSON: " .. tostring(bad) end
    local kind = event["type"]
    local at = event["index"]
    local index = if at is integer then at elseif at is number then math.tointeger(at) or -1 else -1 end
    if kind == "message_start" then
      message = copy(event["message"])
      for k, v in pairs(copy(message["usage"])) do
        if v ~= Json.null then usage[k] = v end
      end
      started = true
    elseif kind == "content_block_start" then
      blocks[index] = copy(event["content_block"])
      if index > last then last = index end
    elseif kind == "content_block_delta" then
      local block = blocks[index]
      if block == nil then return false, "a delta for a block not started: " .. tostring(index) end
      local piece = copy(event["delta"])
      if delta ~= nil then
        local piece_kind, words = piece["type"], piece["text"]
        local said: string? = nil
        if piece_kind == "text_delta" and words is string then said = words end
        delta({ index = index, kind = if piece_kind is string then piece_kind else "" end, text = said })
      end
      for k, v in pairs(piece) do
        if k == "partial_json" and v is string then
          partial[index] = (partial[index] or "") .. v
        elseif k ~= "type" and v is string then
          local had = block[k]
          block[k] = (if had is string then had else "" end) .. v
        elseif k == "citation" then
          local list, _ = Json.to_array(block["citations"])
          local more: mut {Json.Value} = {}
          for _, c in ipairs(list or {}) do
            more[#more + 1] = c
          end
          more[#more + 1] = v
          block["citations"] = Json.array(more)
        end
      end
    elseif kind == "content_block_stop" then
      local json = partial[index]
      local block = blocks[index]
      -- A call with no input streams none: the start's input stands.
      if json ~= nil and block ~= nil and not json:match("^%s*$") then
        local input, input_bad = Json.decode(json, { null_value = Json.null })
        if input == nil then
          return false, "a tool call's streamed input is not JSON: " .. tostring(input_bad)
        end
        block["input"] = input
        partial[index] = nil
      end
    elseif kind == "message_delta" then
      for k, v in pairs(copy(event["delta"])) do
        message[k] = v
      end
      -- Its counts are the whole so far; a null leaves the start's.
      for k, v in pairs(copy(event["usage"])) do
        if v ~= Json.null then usage[k] = v end
      end
    elseif kind == "message_stop" then
      stopped = true
    elseif kind == "error" then
      local e = copy(event["error"])
      local said = e["message"]
      local named = e["type"]
      return false, "the stream failed: " .. (if named is string then named .. ": " else "" end) ..
        (if said is string then said else data end)
    end
    return true, ""
  end

  local ok, why = Sse.read(function(): (string | false) | (nil, Failure)
    local chunk, read_why = read()
    if chunk ~= nil then return chunk end
    if read_why == "" then return false end
    return nil, Failure.new(read_why)
  end, function(data: string): (boolean) | (nil, Failure)
    local fine, act_why = act(data)
    if not fine then return nil, Failure.new(act_why) end
    return not stopped
  end, { partial = true, max_bytes = 64 * 1024 * 1024 })
  if ok == nil then return nil, why.message end
  if not started then return nil, "the stream ended before its message began" end
  if not stopped then return nil, "the stream ended before its message did" end
  local content: mut {Json.Value} = {}
  for i = 0, last do
    local block = blocks[i]
    if block ~= nil then content[#content + 1] = block end
  end
  message["content"] = Json.array(content)
  message["usage"] = usage
  return message, ""
end

return Stream
