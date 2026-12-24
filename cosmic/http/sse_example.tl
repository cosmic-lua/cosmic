--- Worked examples for [`cosmic.http.sse`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Failure = require("cosmic.failure")
local Sse = require("cosmic.http.sse")
local Stream = require("cosmic.stream")

local record Example
end

--- Each event handled as it comes. The stream here is a string read 5
--- bytes at a time; a program reads a response of [`Http.open`] the same way.
--- An event is whole wherever the reads cut it, and "[DONE]" stops the read. A
--- stream that ends with no "[DONE]" was cut short, which `read` does not say.
function Example.read()
  local response = Stream.from_string("data: one\n\n: a comment\n\ndata: two\ndata: lines\n\n" ..
      "data: [DONE]\n\ndata: never read\n\n", 5)
  local seen: mut {string} = {}
  local done = false
  assert(Sse.read(function(): (string | false) | (nil, Failure) return response:read() end,
    function(event: Sse.Received): (boolean) | (nil, Failure)
      if event.data == "[DONE]" then
        done = true
        return false
      end
      seen[#seen + 1] = event.data
      return true
    end))
  for _, data in ipairs(seen) do
    print(data)
  end
  assert(done and #seen == 2 and seen[1] == "one" and seen[2] == "two\nlines")
end

--- The events of a stream already read whole, as a test of a server reads
--- one. The last has no blank line after it, so it was cut short and is
--- left out.
function Example.events()
  local events = Sse.events("event: tick\r\ndata: 1\r\n\r\nid: 7\ndata: 2\n\ndata: 3\n")
  for _, event in ipairs(events) do
    print(event.event, event.data)
  end
  assert(#events == 2 and events[1]!.event == "tick" and events[1]!.data == "1")
  assert(events[2]!.event == "message" and events[2]!.id == "7")
end

--- A client that goes on where a lost connection stopped: it sends the
--- last id it saw back, and waits as long as the server asked.
function Example.Received()
  local headers: mut {string: string | {string}} = {}
  local wait_ms = 1000
  for _, event in ipairs(Sse.events("retry: 50\nid: 41\ndata: one\n\ndata: two\n\nid: 42\ndata: cut")) do
    local id = event.id
    if id ~= nil then headers["Last-Event-ID"] = id end
    wait_ms = event.retry_ms or wait_ms
  end
  print(headers["Last-Event-ID"], wait_ms) -- 41 50
  assert(headers["Last-Event-ID"] == "41" and wait_ms == 50)
end

--- An event written for the wire: a data line for every line of the text,
--- so text from a user cannot start a field or end the event.
function Example.format()
  local wire = Sse.format({ event = "note", id = "7", data = "line one\nevent: forged" })
  print(wire)
  assert(wire == "event: note\nid: 7\ndata: line one\ndata: event: forged\n\n")
end

return Example
