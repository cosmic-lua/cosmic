--- One HTTP/1.1 exchange over a stream already open: the upgrade that
--- begins a DERP connection ([`cosmic.tailnet.derp`]) or one to the
--- control server ([`cosmic.tailnet.control`]), whose stream then
--- carries another protocol, and control's `GET /key`.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Message = require("cosmic.http.message")
local Poll = require("cosmic.poll")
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

  --- Opens a WebSocket to a `wss://` or `ws://` URL, offering
  --- `protocols`, as a stream of bytes: what each binary message holds,
  --- in order, with no mark of where one ends. It may wait: a caller that
  --- has waited enough cancels its task.
  type WebSocketDial = function(url: string, protocols: {string}): (Stream.Duplex) | (nil, Failure)
end

--- What `dial` opens to `url`, which has `limit_ns` to do so. A stream
--- that comes later is closed. Outside a task of [`Poll.run`] no limit
--- holds but `dial`'s own.
function Exchange.web_socket(dial: Exchange.WebSocketDial, url: string, protocols: {string}, limit_ns: integer): (Stream.Duplex) | (nil, Failure)
  if not Poll.in_task() then return dial(url, protocols) end
  local over = false
  local made: Stream.Duplex? = nil
  local why: Failure? = nil
  local task = Poll.spawn(function()
    local ran, raised = pcall(function()
      local stream, refused = dial(url, protocols)
      if stream ~= nil and over then
        local _, _ = stream:close()
        return
      end
      made, why = stream, refused
    end)
    if not ran then why = Failure.new("the WebSocket's opener raised: " .. tostring(raised)) end
  end)
  local given = false
  -- Also where the task that waits here is cancelled or killed.
  local _ <close> = Defer.new(function()
    over = true
    task:cancel()
    local stream: Stream.Duplex? = made
    if stream ~= nil and not given then local _, _ = stream:close() end
  end)
  local joined, late = task:join(limit_ns)
  local stream: Stream.Duplex? = made
  if stream ~= nil then
    given = true
    return stream
  end
  local refused: Failure? = why
  if refused ~= nil then return nil, refused end
  return nil, if joined then Failure.new("the WebSocket's opener gave no stream") else late end
end

--- The Host header of `host` at `port`, over TLS where `secure`.
function Exchange.authority(host: string, port: integer, secure: boolean): string
  return Ip.authority(host, if port ~= (if secure then 443 else 80 end) then port else nil end)
end

--- Writes `request` and reads the response, of `status`, its body at
--- most 1 MiB. Nil and a [`Failure`] for any other status, as soon as
--- the head is read. No read begins once `timeout_ns` has passed since
--- the request; how long one lasts is the stream's own limit.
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

return Exchange
