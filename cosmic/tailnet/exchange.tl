--- One HTTP/1.1 exchange over a stream already open: the upgrade that
--- begins a DERP connection ([`cosmic.tailnet.derp`]) or one to the
--- control server ([`cosmic.tailnet.control`]), whose stream then
--- carries another protocol, and control's `GET /key`.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Message = require("cosmic.http.message")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

--- The most bytes of a response's body.
local BODY_MOST <const> = 1024 * 1024

local record Exchange
  --- What a server answered.
  record Answer
    --- The response, its body "".
    response: Message.Response
    body: string
    --- The bytes read past the response.
    rest: string
  end
end

--- The Host header of `host` at `port`, over TLS where `secure`.
function Exchange.authority(host: string, port: integer, secure: boolean): string
  local name = if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end
  if port == (if secure then 443 else 80 end) then return name end
  return name .. ":" .. tostring(port)
end

--- Writes `request` and reads the response, of `status`, its body at
--- most 1 MiB. Nil and a [`Failure`] for any other status, as soon as
--- the head is read, and once `timeout_ns` has passed at the end of a
--- read, whose own limit is the stream's.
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
      return nil, Failure.new("the server did not answer in time")
    end
    local chunk, why = reader:read()
    if chunk == nil then return nil, Failure.within(why, "reading the server's HTTP response") end
    local step = if chunk == false then steps:finish() else steps:feed(chunk) end
    while chunk ~= false and (step.status == "head" or step.status == "data") do
      if step.status == "data" then
        -- Not the reader's `body_bytes`, which refuses a head by the
        -- length it names, before its status is known.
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

--- Writes `request`, which asks to switch to `protocol`, and reads the
--- 101 that does: the bytes read past it, `protocol`'s first, or nil and
--- why the server did not switch.
function Exchange.upgrade(reader: Stream.Reader, writer: Stream.Writer, request: string, protocol: string,
                          timeout_ns: integer): (string) | (nil, Failure)
  local answer, why = Exchange.run(reader, writer, request, 101, timeout_ns)
  if answer == nil then return nil, why end
  local switched = answer.response.headers["upgrade"] or ""
  if switched:lower() ~= protocol:lower() then
    return nil, Failure.new(("the server switched to %q, not %s"):format(switched, protocol))
  end
  return answer.rest
end

return Exchange
