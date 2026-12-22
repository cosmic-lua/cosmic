--- [`cosmic.tailnet.exchange`] over responses in memory, read a few
--- bytes at a time.

local Exchange = require("cosmic.tailnet.exchange")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")

--- A Writer that keeps what is written.
local class Capture is Stream.Writer
  mut written: string

  function write(self, data: string): (true) | (nil, Failure)
    self.written = self.written .. data
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

local LIMIT <const> = Clock.seconds(10)

local function run(response: string, status: integer): (Exchange.Answer) | (nil, Failure)
  local sent: Capture = { written = "" }
  local answer, why = Exchange.run(Stream.from_string(response, if #response > 1000 then 65536 else 5 end), sent, "asked", status, LIMIT)
  assert(sent.written == "asked", sent.written)
  if answer == nil then return nil, why end
  return answer
end

local function test_authority_leaves_out_the_schemes_own_port()
  assert(Exchange.authority("a.test", 443, true) == "a.test")
  assert(Exchange.authority("a.test", 443, false) == "a.test:443")
  assert(Exchange.authority("::1", 80, false) == "[::1]")
  assert(Exchange.authority("::1", 80, true) == "[::1]:80")
end

--- A body is read whole, by its length or to the end of the stream.
local function test_a_body_is_read_whole()
  local answer = assert(run("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nhello there", 200))
  assert(answer.body == "hello there" and answer.rest == "", answer.body)
  answer = assert(run("HTTP/1.1 200 OK\r\n\r\nto the end", 200))
  assert(answer.body == "to the end" and answer.response.status == 200, answer.body)
end

--- Another status is refused by the head alone, whatever its body; a
--- response cut short, one past 1 MiB, one that is no HTTP and none at all fail.
local function test_what_is_not_the_answer_fails()
  local none, why = run("HTTP/1.1 403 Forbidden\r\nContent-Length: 999999999\r\n\r\n", 101)
  assert(none == nil and why.message == "the server answered 403 Forbidden, not 101", tostring(why))
  none, why = run("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhi", 200)
  assert(none == nil and why!.message:find("does not read", 1, true) ~= nil, tostring(why))
  none, why = run("HTTP/1.1 200 OK\r\n\r\n" .. string.rep("x", 1024 * 1024 + 1), 200)
  assert(none == nil and why!.message:find("is past 1048576 bytes", 1, true) ~= nil, tostring(why))
  none, why = run("SSH-2.0-server\r\n", 200)
  assert(none == nil and why!.message:find("does not read", 1, true) ~= nil, tostring(why))
  none, why = run("", 200)
  assert(none == nil and why!.message:find("before it answered", 1, true) ~= nil, tostring(why))
end

--- The limit holds over every read together, not each alone.
local function test_an_answer_past_the_limit_fails()
  local sent: Capture = { written = "" }
  local none, why = Exchange.run(Stream.from_string("HTTP/1.1 200 OK\r\n\r\n", 1), sent, "asked", 200, 0)
  assert(none == nil and why.message:find("in time", 1, true) ~= nil, tostring(why))
end

--- An upgrade gives the bytes past the 101, and fails where the server
--- switched to another protocol or names none.
local function test_an_upgrade_is_to_the_protocol_asked_for()
  local function upgrade(header: string): (string) | (nil, Failure)
    local sent: Capture = { written = "" }
    local response = "HTTP/1.1 101 Switching Protocols\r\n" .. header .. "\r\nframes"
    local rest, why = Exchange.upgrade(Stream.from_string(response), sent, "asked", "DERP", LIMIT)
    if rest == nil then return nil, why end
    return rest
  end
  assert(assert(upgrade("Upgrade: derp\r\n")) == "frames")
  local none, why = upgrade("Upgrade: websocket\r\n")
  assert(none == nil and why.message:find('switched to "websocket", not DERP', 1, true) ~= nil, tostring(why))
  assert(upgrade("") == nil)
end
