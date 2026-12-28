--- Internal: a request body read from a caller's [`Stream.Reader`], for
--- [`cosmic.http.h1`] and [`cosmic.http.h2`].

local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

--- Returns the next chunk from `reader` via `read`, turning a raise into a failure. The body is read in a task the
--- caller did not create, so a raise there would end the whole run.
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

--- Wraps a caller's `reader` as the body of one request. The caller is responsible for closing `reader`.
local class Body is Stream.Reader
  reader: Stream.Reader
  --- `opts.body_length`, which the body is held to.
  length?: integer
  mut total: integer
  --- The chunk that reached `length`.
  mut held: string
  mut ended: boolean
  --- The failure that stopped reading the body, once one occurs.
  mut trouble?: Failure

  --- Returns the next non-empty chunk. The chunk that reaches `length` is returned only after the next read ends the
  --- body. The server treats the body as complete at its last byte, so a failing read must not look complete.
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

--- Returns a request body that reads from `reader`, constrained to `length` bytes when given.
function Upload.body(reader: Stream.Reader, length: integer?): Upload.Body
  local body: Body = { reader = reader, length = length, total = 0, held = "", ended = false, trouble = nil, skip = nil }
  return body
end

return Upload
