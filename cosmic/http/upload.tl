--- Internal: a request body read from a caller's [`Stream.Reader`], for
--- [`cosmic.http.h1`] and [`cosmic.http.h2`].

local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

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

--- A caller's `reader` as the body of one request, which it stays the
--- caller's to close.
local class Body is Stream.Reader
  reader: Stream.Reader
  --- `opts.body_length`, which the body is held to.
  length?: integer
  mut total: integer
  --- The chunk that reached `length`.
  mut held: string
  mut ended: boolean
  --- Why the body could not be read whole, once it could not.
  mut trouble?: Failure

  --- The next chunk, never empty. The one that reaches `length` is given
  --- only once the read after it ends the body: the server takes the body
  --- as whole at its last byte, and one that fails must not be taken so.
  function read(self, _?: integer): (string | false) | (nil, Failure)
    local trouble = self.trouble
    if trouble ~= nil then return nil, trouble end
    local length = self.length
    while not self.ended do
      local chunk, why = body_read(self.reader)
      if chunk == nil then
        return self:fail(Failure.within(why, "http: cannot read the request's body"))
      end
      if chunk == false then
        if length ~= nil and self.total < length then
          return self:fail(Failure.new(("http: the request's body ended after %s, short of opts.body_length, %d")
              :format(String.counted(self.total, "byte"), length)))
        end
        self.ended = true
        if self.held ~= "" then return self.held end
      else
        self.total = self.total + #chunk
        if length ~= nil and self.total > length then
          return self:fail(Failure.new(("http: the request's body is longer than opts.body_length, %s")
              :format(String.counted(length, "byte"))))
        end
        if length ~= nil and self.total == length then
          self.held = self.held .. chunk
        elseif chunk ~= "" then
          return chunk
        end
      end
    end
    return false
  end

  function fail(self, why: Failure): (nil, Failure)
    self.trouble = why
    return nil, why
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

local record Upload
  type Body = Body
end

--- `reader` as the body of one request, of `length` bytes when given.
function Upload.body(reader: Stream.Reader, length: integer?): Upload.Body
  local body: Body = { reader = reader, length = length, total = 0, held = "", ended = false, trouble = nil, skip = nil }
  return body
end

return Upload
