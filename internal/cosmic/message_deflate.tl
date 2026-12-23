--- permessage-deflate (RFC 7692), the compression a WebSocket's ends agree
--- on in their handshake: what each says of it in a
--- `Sec-WebSocket-Extensions` header, and the messages packed and
--- unpacked. [`cosmic.http.websocket`] frames them.
---
--- A server holds what it sends to the window a client asks for, from 9
--- bits (512 bytes); the library writes none of 8, so it declines that. A
--- client offers to be asked for none, and every other window is 32 KiB,
--- deflate's largest.
--- @computes

local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local raw = require("internal.cosmic.compress")

--- What two ends agreed on.
local record Agreed
  --- Whether this end's messages may refer to its earlier ones, so its
  --- compressor lasts between them.
  send_kept: boolean
  --- Whether the peer's may.
  receive_kept: boolean
  --- The window of this end's messages: 2 to this power, in bytes.
  send_bits: integer
  --- The header a server answers with; "" at a client.
  answer: string
end

--- What ends each message's deflate data, left out on the wire: the
--- length of the empty stored block a flush writes.
local TAIL <const> = "\0\0\255\255"

--- Frees what `stream` holds in C now: the collector does not see its size.
local function free(stream: raw.Stream?)
  if stream ~= nil then local _held <close> = stream end
end

--- One socket's compressor and decompressor.
local class Codec
  agreed: Agreed
  --- Between messages, where `send_kept`: a third of a megabyte.
  mut deflater?: raw.Stream
  --- What compressed the last message, until [`sent`] says that it went.
  mut unsent?: raw.Stream
  --- Between messages, where `receive_kept`: 43 KB.
  mut inflater?: raw.Stream

  --- `data`, one message, compressed; nil and why where there is no
  --- memory for a compressor, or it fails. Once it is written, call `sent`: without
  --- it the next message refers to none before it, so one that never
  --- went, or a raise here, leaves the peer able to read those after.
  function pack(self, data: string): (string) | (nil, Failure)
    free(self.unsent)
    self.unsent = nil
    local deflater = self.deflater
    self.deflater = nil
    if deflater == nil then
      local made, why = raw.deflater("raw", nil, self.agreed.send_bits)
      if made == nil then return nil, why end
      deflater = made
    end
    local body, why = deflater:update(data)
    if body == nil then return nil, why end
    local rest, rest_why = deflater:flush()
    if rest == nil then return nil, rest_why end
    body = body .. rest
    if self.agreed.send_kept then self.unsent = deflater else free(deflater) end
    assert(body:sub(-#TAIL) == TAIL, "a flush ends with an empty stored block")
    return body:sub(1, -#TAIL - 1)
  end

  --- The message packed last is written: the next may refer to it.
  function sent(self)
    self.deflater, self.unsent = self.unsent, nil
  end

  --- The message `data` is the compressed bytes of, `max` bytes at most;
  --- nil and why, with the close code it is refused with (1007 for bytes
  --- that are no deflate data, 1009 for one longer), after which the
  --- codec is done. Data cut short within a block takes [`TAIL`] for more
  --- of it, often unseen: a message does not say its own length.
  function unpack(self, data: string, max: integer): (string) | (nil, Failure)
    local inflater = self.inflater
    self.inflater = nil
    if inflater == nil then
      local made, why = raw.inflater("raw")
      if made == nil then return nil, why end
      inflater = made
    end
    -- One byte past the limit tells, so a small message that inflates to
    -- far more costs no more than one that fits.
    local out, why = inflater:update(data .. TAIL, max + 1)
    if out == nil then
      return nil, Failure.coded("websocket: a message does not inflate: " .. tostring(why), 1007)
    end
    if #out > max then
      free(inflater)
      return nil, Failure.coded(("websocket: a message inflates to more than the %d bytes taken"):format(max), 1009)
    end
    if inflater:done() then
      -- The peer ended the deflate stream with the message (RFC 7692
      -- 7.2.3.4), and begins another with its next. More streams within
      -- one message are refused: each would cost a new window.
      local rest = inflater:rest()
      free(inflater)
      if rest ~= TAIL and rest ~= "\0" .. TAIL then
        return nil, Failure.coded("websocket: a message goes on past the end of its deflate data", 1007)
      end
    elseif self.agreed.receive_kept then
      self.inflater = inflater
    else
      free(inflater)
    end
    return out
  end

  --- Frees what is held between messages.
  function close(self)
    free(self.deflater)
    free(self.unsent)
    free(self.inflater)
    self.deflater, self.unsent, self.inflater = nil, nil, nil
  end
end

local record MessageDeflate
  type Agreed = Agreed
  type Codec = Codec
end

local NAME <const> = "permessage-deflate"

--- The parameters the extension has, and whether each is a window's size.
local PARAMS <const>: {string:boolean} = {
  server_no_context_takeover = false, client_no_context_takeover = false,
  server_max_window_bits = true, client_max_window_bits = true,
}

--- The name of `element`, one extension of a header, and its parameters:
--- "" for one with no value. Nil for the parameters where one is none of
--- permessage-deflate's, is given twice or has a value it cannot.
local function parsed(element: string): string, {string:string}?
  local name = ""
  local params: mut {string:string} = {}
  local first = true
  for piece in (element .. ";"):gmatch("([^;]*);") do
    local text = Fields.trim(piece)
    if first then
      name, first = text:lower(), false
    else
      local key, value = text:match("^(" .. Fields.TOKEN .. ")[ \t]*=[ \t]*(.+)$")
      key = (key or text):lower()
      value = if value ~= nil then value:match('^"(.*)"$') or value else "" end
      local sized = PARAMS[key]
      if sized == nil or params[key] ~= nil then return name, nil end
      local bits = value:match("^[89]$") or value:match("^1[0-5]$")
      if value ~= "" and not (sized and bits ~= nil) then return name, nil end
      if key == "server_max_window_bits" and value == "" then return name, nil end
      params[key] = value
    end
  end
  return name, params
end

--- What a client offers: messages compressed each alone, or, where
--- `kept`, with reference to those before.
function MessageDeflate.offer(kept: boolean): string
  if kept then return NAME end
  return NAME .. "; server_no_context_takeover; client_no_context_takeover"
end

--- What a server makes of `header`, what the client offers: what they
--- agree on, by the first offer it can take; nil where it takes none.
function MessageDeflate.agree(header: string?, kept: boolean): Agreed?
  if header == nil then return nil end
  for element in header:gmatch("[^,]+") do
    local name, params = parsed(element)
    local bits = if params ~= nil then params["server_max_window_bits"] else nil end
    if name == NAME and params ~= nil and bits ~= "8" then
      local send_kept = kept and params["server_no_context_takeover"] == nil
      local receive_kept = kept and params["client_no_context_takeover"] == nil
      local answer = NAME .. (if send_kept then "" else "; server_no_context_takeover" end) ..
        (if receive_kept then "" else "; client_no_context_takeover" end) ..
        (if bits ~= nil then "; server_max_window_bits=" .. bits else "" end)
      return { send_kept = send_kept, receive_kept = receive_kept, answer = answer,
        send_bits = if bits ~= nil then assert(math.tointeger(tonumber(bits))) else 15 end }
    end
  end
  return nil
end

--- What a client that offered [`MessageDeflate.offer`]`(kept)` makes of
--- `header`, the server's answer; nil and why where it is no answer to it.
function MessageDeflate.answered(header: string, kept: boolean): (Agreed) | (nil, string)
  local name, params = parsed(header)
  if name ~= NAME then return nil, "the server took an extension that was not offered" end
  if params == nil or params["client_max_window_bits"] ~= nil then
    return nil, "the server's " .. NAME .. " has a parameter that was not offered"
  end
  if not kept and params["server_no_context_takeover"] == nil then
    return nil, "the server did not agree to compress each message alone"
  end
  return {
    send_kept = kept and params["client_no_context_takeover"] == nil,
    receive_kept = params["server_no_context_takeover"] == nil,
    send_bits = 15,
    answer = "",
  }
end

--- A codec for one socket.
function MessageDeflate.codec(agreed: Agreed): Codec
  return { agreed = agreed, deflater = nil, unsent = nil, inflater = nil }
end

return MessageDeflate
