--- @public
--- A streamed reply of the Messages API (`"stream": true`), read as
--- server-sent events and put back together as the message the API
--- sends without a stream: its content blocks whole, a tool call's
--- input decoded, the usage of its start and its end in one. A call
--- whose input is not JSON (cut off by max_tokens, say) keeps an empty
--- input, and the message's `bad_calls` says why, by the call's id, so
--- the agent tells the model rather than fail the turn.
---
---     local message, why = Stream.message(read, function(piece) first = Clock.now_ns() end)

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sse = require("cosmic.http.sse")

local record Stream
  --- Reads the next bytes of the stream: `false` at its end, nil and a
  --- failure where it failed, as a [`cosmic.stream`] Reader's `read`
  --- does ([`Sse.read`] takes it as it is).
  type Read = function(): (string | false) | (nil, Failure)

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
function Stream.message(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  local message: mut {string: Json.Value} = {}
  local usage: mut {string: Json.Value} = {}
  local blocks: mut {integer: mut {string: Json.Value}} = {}
  local partial: mut {integer: string} = {}
  -- The calls whose input came broken, by id: why.
  local broken: mut {string: Json.Value} = {}
  local last = -1
  local started, stopped = false, false

  --- Acts on one event's data: nil and why where the stream says it failed.
  local function act(data: string): (true) | (nil, Failure)
    local event, bad = Json.decode_object(data, { null_value = Json.null })
    if event == nil then return nil, Failure.within(bad, "a streamed event is not JSON") end
    local kind = event["type"]
    local at = event["index"]
    local index = Json.integer_of(at) or -1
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
      if block == nil then
        return nil, Failure.new("a delta for a block not started: " .. tostring(index))
      end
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
        local input, input_bad = Json.decode_object(json, { null_value = Json.null })
        if input == nil then
          -- The call goes to the model as one not run, so it can send it again: a turn is not lost to it.
          local id = block["id"]
          if id is string then
            broken[id] = "its input is not a JSON object (" .. tostring(input_bad) .. "): " .. json:sub(1, 200)
            local none: {string: Json.Value} = {}
            block["input"] = none
          else
            return nil, Failure.within(input_bad, "a tool call's streamed input is not a JSON object")
          end
        else
          block["input"] = input
        end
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
      return nil, Failure.new("the stream failed: " .. (if named is string then named .. ": " else "" end) ..
          (if said is string then said else data end))
    end
    return true
  end

  local ok, why = Sse.read(read, function(event: Sse.Received): (boolean) | (nil, Failure)
    local fine, act_why = act(event.data)
    if not fine then return nil, act_why end
    return not stopped
  end, { partial = true, max_bytes = 64 * 1024 * 1024 })
  if ok == nil then return nil, why end
  if not started then return nil, Failure.new("the stream ended before its message began") end
  if not stopped then return nil, Failure.new("the stream ended before its message did") end
  local content: mut {Json.Value} = {}
  for i = 0, last do
    local block = blocks[i]
    if block ~= nil then content[#content + 1] = block end
  end
  message["content"] = Json.array(content)
  message["usage"] = usage
  if next(broken) ~= nil then message["bad_calls"] = broken end
  return message
end

return Stream
