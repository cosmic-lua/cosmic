--- One HTTP/1.1 exchange over an open stream. Used for the upgrade that begins a DERP connection
--- ([`cosmic.tailnet.derp`]) or a control server connection ([`cosmic.tailnet.control`]), and for control's
--- `GET /key`. After an upgrade, the stream carries another protocol.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Message = require("cosmic.http.message")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

--- Maximum bytes in a response body.
local BODY_MOST <const> = 1024 * 1024

local record Exchange
  --- The server's response.
  record Answer
    --- The response, with its body set to "".
    response: Message.Response
    body: string
    --- The bytes read past the response.
    rest: string
  end
end

--- Returns the Host header for `host` at `port`, over TLS when `secure` is true.
function Exchange.authority(host: string, port: integer, secure: boolean): string
  return Ip.authority(host, if port ~= (if secure then 443 else 80 end) then port else nil end)
end

--- Writes `request` and reads the response, expecting `status` and a body of at most 1 MiB. Returns nil and a
--- [`Failure`] for any other status as soon as the head is read. No read starts once `timeout_ns` has passed since
--- the request. How long a read lasts is the stream's own limit.
function Exchange.run(reader: Stream.Reader, writer: Stream.Writer, request: string, status: integer,
                      timeout_ns: integer): (Exchange.Answer) | (nil, Failure)
  local ok, unsent = writer:write(request)
  if not ok then return nil, unsent end
  local steps = Message.response_steps()
  local deadline = Clock.monotonic_ns() + timeout_ns
  local response: Message.Response? = nil
  local body: mut {string} = {}
  local have = 0
  while true do
    if Clock.monotonic_ns() > deadline then
      return nil, Failure.timeout("the server did not answer in time")
    end
    local chunk, why = reader:read()
    if chunk == nil then return nil, Failure.within(why, "reading the server's HTTP response") end
    local step = if chunk == false then steps:finish() else steps:feed(chunk) end
    while chunk ~= false and (step.status == "head" or step.status == "data") do
      if step.status == "data" then
        -- Do not use the reader's `body_bytes` option: it refuses a head by its declared length before the status is
        -- known.
        local piece = step.piece!
        have = have + #piece
        if have > BODY_MOST then
          return nil, Failure.new("the server's response is past " .. String.counted(BODY_MOST, "byte"))
        end
        body[#body + 1] = piece
      else
        local head = step.response!
        if head.status ~= status then
          return nil, Failure.new(("the server answered %d %s, not %d"):format(head.status, head.reason, status))
        end
        response = head
      end
      step = steps:feed(chunk, step.next)
    end
    if step.status == "done" then
      return {
        response = assert(response, "a response read whole has a head"), body = table.concat(body),
        rest = if chunk == false then "" else chunk:sub(step.next) end,
      }
    elseif step.status == "empty" then
      return nil, Failure.new("the server closed the connection before it answered")
    elseif step.status == "refused" then
      return nil, Failure.new("the server's HTTP response does not read: " .. step.reason)
    end
  end
end

return Exchange
