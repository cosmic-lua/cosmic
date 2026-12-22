--- Internal: a request body read from a [`Stream.Reader`], for the
--- transfers of [`cosmic.http`] that send one: curl's, and the
--- HTTP/1.1 exchange of [`cosmic.http.h1`].

local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

local record Upload
end

--- The next chunk of `reader`, as its `read` gives it, a raise included
--- as its failure: the body is read in a task the caller never made,
--- whose raise would end the whole run.
local function body_read(reader: Stream.Reader): (string | false) | (nil, Failure)
  local chunk: (string | false)? = nil
  local why: Failure? = nil
  local ran, raised = pcall(function()
    local got, trouble = reader:read()
    chunk, why = got, trouble
  end)
  if not ran then return nil, Failure.new("the body's read raised: " .. tostring(raised)) end
  if chunk == nil then return nil, why or Failure.new("the body's read returned nothing") end
  return chunk!
end

--- Hands each chunk of `reader` to `send` until the body's end: true
--- then, or false once `send` answers false, the transfer taking no
--- more. Nil and why where a read fails or the body is not of `length`
--- bytes, when given. The chunk that reaches `length` is sent only once
--- the read after it ends the body: the server takes the body as whole
--- at its last byte, and a body that fails must not be taken so.
function Upload.pour(reader: Stream.Reader, length: integer?, send: function(chunk: string): boolean): (boolean) | (nil, Failure)
  local total = 0
  local held: string? = nil
  while true do
    local chunk, why = body_read(reader)
    if chunk == nil then return nil, Failure.within(why, "http: cannot read the request's body") end
    if chunk == false then
      if length ~= nil and total < length then
        return nil, Failure.new(("http: the request's body ended after %s, short of opts.body_length, %d")
            :format(String.counted(total, "byte"), length))
      end
      return held == nil or send(held)
    end
    total = total + #chunk
    if length ~= nil and total > length then
      return nil, Failure.new(("http: the request's body is longer than opts.body_length, %s")
          :format(String.counted(length, "byte")))
    end
    if length ~= nil and total == length then
      held = (held or "") .. chunk
    elseif not send(chunk) then
      return false
    end
  end
end

return Upload
