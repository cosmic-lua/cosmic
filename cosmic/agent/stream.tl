--- @public
--- Reassembles a streamed Messages API reply (`"stream": true`) from server-sent events into the same message shape
--- as a non-streamed reply. Content blocks are complete, tool call inputs are decoded, and start and end usage counts
--- are combined. If a tool call's input is not valid JSON (for example, cut off by max_tokens), its input stays empty
--- and `bad_calls` records the reason by call id so the agent can tell the model instead of failing the turn.
---
--- The parts that any provider's stream needs are here too, for the readers of [`cosmic.agent.openai`],
--- [`cosmic.agent.gemini`] and [`cosmic.agent.openrouter`]: its events ([`Stream.events`]), a call's input, a count of
--- tokens and an error's words. So are the parts that a request needs: the blocks of a message and the tools.
---
---     local message, why = Stream.message(read, function(piece) first = Clock.now_ns() end)

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sse = require("cosmic.http.sse")
local sys = require("cosmic.sys")

local record Stream
  --- Reads the next bytes of the stream. Returns `false` at end of stream, or nil and a failure on error, matching a
  --- [`cosmic.stream`] Reader's `read` ([`Sse.read`] takes it directly).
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

  --- A tool that the model can call.
  record Tool
    --- "" if its definition has no name.
    name: string
    --- "" if its definition has no description.
    description: string
    --- The JSON Schema of its input. An empty object if its definition has none.
    schema: Json.Value
  end
end

--- Returns a mutable shallow copy of the JSON object `v`, or an empty table if `v` is not an object.
local function copy(v?: Json.Value): mut {string: Json.Value}
  local out: mut {string: Json.Value} = {}
  local from, _ = Json.to_object(v)
  for k, x in pairs(from or {}) do
    out[k] = x
  end
  return out
end

--- Reads events from a provider's stream and passes each JSON object to `act` until `act` returns true. Returns true
--- if `act` or a `[DONE]` event completes the reply, or false if the stream ends first. Returns nil and a failure if
--- reading fails, the stream has no events, or `act` fails.
function Stream.events(read: Stream.Read, act: function(event: {string: Json.Value}): (boolean) | (nil, Failure)):
    (boolean) | (nil, Failure)
  local started, whole = false, false
  local ok, why = Sse.read(read, function(event: Sse.Received): (boolean) | (nil, Failure)
    if event.data:match("^%s*%[DONE%]%s*$") ~= nil then
      whole = true
      return false
    end
    local object, bad = Json.decode_object(event.data, { null_value = Json.null })
    if object == nil then return nil, Failure.within(bad, "a streamed event is not JSON") end
    started = true
    local ended, act_why = act(object)
    if ended == nil then return nil, act_why end
    whole = ended
    return not ended
  end, { partial = true, max_bytes = 64 * 1024 * 1024 })
  if ok == nil then return nil, why end
  if not started then return nil, Failure.new("the stream ended before its message began") end
  return whole
end

--- Returns the error text from a stream or reply error `e`: its code (or type) and message, or the whole encoded
--- value if it has no message.
function Stream.said(e?: Json.Value): string
  if e == nil or e == Json.null then return "an error" end
  if e is string then return e end
  local err = Json.object_of(e) or {}
  local message, code, kind = err["message"], err["code"], err["type"]
  if not (message is string) then
    local whole, _ = Json.encode(e)
    return whole or "an error"
  end
  -- An event that is the error itself has the type "error", which says nothing.
  local named = if code is string or code is number then tostring(code) .. ": "
    elseif kind is string and kind ~= "error" then kind .. ": " else "" end
  return named .. message
end

--- Returns the blocks of a message's `content`, or of a tool result's. A string is one text block. Returns an empty list
--- if `content` is neither a string nor an array.
function Stream.blocks(content?: Json.Value): {Json.Value}
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- Returns the tools in `definitions`, an array in the form of the Messages API, without the items that are not objects.
--- Returns an empty list if `definitions` is not an array.
function Stream.tools(definitions: Json.Value): {Stream.Tool}
  local out: mut {Stream.Tool} = {}
  local none: {string: Json.Value} = {}
  for _, item in ipairs(Json.array_of(definitions) or {}) do
    local tool = Json.object_of(item)
    if tool ~= nil then
      local schema = tool["input_schema"]
      out[#out + 1] = { name = Json.string_of(tool["name"]) or "", description = Json.string_of(tool["description"]) or "",
        schema = if schema == nil then none else schema end }
    end
  end
  return out
end

--- Decodes a streamed tool call's `json` input, returning an empty table for blank text. Returns nil and a failure if
--- `json` is not a JSON object (for example, cut off by max_tokens). The failure goes into the message's `bad_calls`
--- so the model is told and can send the call again.
function Stream.input(json: string): ({string: Json.Value}) | (nil, Failure)
  local none: {string: Json.Value} = {}
  if json:match("^%s*$") ~= nil then return none end
  local input, bad = Json.decode_object(json, { null_value = Json.null })
  if input ~= nil then return input end
  return nil, Failure.new("its input is not a JSON object (" .. tostring(bad) .. "): " .. json:sub(1, 200))
end

--- Returns a reply's token count, clamped between 0 and 2^53 so counts add up to an integer.
function Stream.count(v?: Json.Value): integer
  return math.max(0, math.min(Json.integer_of(v) or 0, 1 << 53))
end

--- Reads and reassembles a streamed message from `read`, or returns nil and a failure. Calls `delta` with each
--- content piece ([`Stream.Piece`]) as it arrives, in order.
function Stream.message(read: Stream.Read, delta?: function(piece: Stream.Piece)): ({string: Json.Value}) | (nil, Failure)
  local message: mut {string: Json.Value} = {}
  local usage: mut {string: Json.Value} = {}
  local blocks: mut {integer: mut {string: Json.Value}} = {}
  local partial: mut {integer: string} = {}
  -- Maps call id to error message for calls with invalid JSON input.
  local broken: mut {string: Json.Value} = {}
  local last = -1
  local started, stopped = false, false

  local whole, why = Stream.events(read, function(event: {string: Json.Value}): (boolean) | (nil, Failure)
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
        local input, wrong = Stream.input(json)
        block["input"] = input or {}
        if input == nil then
          local id = block["id"]
          if not (id is string) then return nil, Failure.within(wrong, "a tool call with no id") end
          broken[id] = tostring(wrong)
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
      local told = event["error"]
      return nil, Failure.new("the stream failed: " .. Stream.said(if told == nil or told == Json.null then event else told end))
    end
    return stopped
  end)
  if whole == nil then return nil, why end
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

--- Returns whether `why` is a connection that was reset, as each is after the machine was away: the model did not fail.
function Stream.was_reset(why: Failure): boolean
  return why.errno == sys.ECONNRESET
end

return Stream
