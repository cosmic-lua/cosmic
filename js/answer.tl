--- Answers the calls of a page, one at a time, over the stream `js:`.
---
--- The program waits for the stream as it would for a connection. The page puts a call on it and resumes the program once, which
--- answers and waits again: so a call has its answer when it returns, and no promise.

local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Wire = require("js.wire")
local sys = require("cosmic.sys")

local record Answer
  --- One thing that a page can call: it reads what it takes and writes what it gives, or returns why it failed.
  type Call = function(Wire.Reader, mut {string}): Failure?
end

local CHUNK <const> = 1 << 20

--- The answer to the call `text`, which begins with its length: a byte, 0 for a value, 1 for a Failure and 2 for an error that was raised, and then it.
local function answer(calls: {Answer.Call}, text: string): string
  local r = Wire.reader(text)
  local call = calls[Wire.count(r) + 1]
  if call == nil then return "\2no such call" end
  local out: mut {string} = { "\0" }
  local ran, why = pcall(call, r, out)
  if not ran then return "\2" .. tostring(why) end
  if why ~= nil then return "\1" .. why.kind .. "\0" .. tostring(why) end
  return table.concat(out)
end

--- Answers until the stream ends. A call and its answer each come after their length, 4 bytes little-endian.
--- @entry the program that [`js.glue`] writes
function Answer.serve(calls: {Answer.Call})
  local fd = assert(sys.open("/dev/url/js:", sys.O_RDWR, 0))
  local waiting: mut {string} = {}
  local have, want = 0, 4
  while true do
    local got, trouble, errno = sys.read(fd, CHUNK)
    if got == nil then
      if errno ~= sys.EAGAIN then error(trouble) end
      assert(Poll.readable(fd))
    elseif got == "" then
      return
    else
      waiting[#waiting + 1] = got
      have = have + #got
      if want == 4 and have >= 4 then
        local length <const>: integer = string.unpack("<I4", table.concat(waiting))
        want = 4 + length
      end
      if want > 4 and have >= want then
        local reply = answer(calls, table.concat(waiting))
        waiting, have, want = {}, 0, 4
        reply = string.pack("<I4", #reply) .. reply
        local at = 1
        while at <= #reply do
          at = at + assert(sys.write(fd, reply:sub(at, at + CHUNK - 1)))
        end
      end
    end
  end
end

return Answer
