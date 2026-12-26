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

--- What a message of JavaScript begins with where it is no call but what a function of JavaScript gave: this, and a byte that is 0 for a value and
--- 1 for the words of what it threw.
local GIVEN <const> = 0xFFFFFFFF

--- The stream and what can be called, once [`Answer.serve`] runs.
local fd = -1
local known: mut {Answer.Call} = {}

--- The next message, after its length, or nil where the stream ended. The page puts one on the stream and then resumes the program, so all of
--- the bytes that are there are of one message.
local function receive(): string?
  local waiting: mut {string} = {}
  local have, want = 0, 4
  while true do
    local got, trouble, errno = sys.read(fd, CHUNK)
    if got == nil then
      if errno ~= sys.EAGAIN then error(trouble) end
      assert(Poll.readable(fd))
    elseif got == "" then
      return nil
    else
      waiting[#waiting + 1] = got
      have = have + #got
      if want == 4 and have >= 4 then
        local length <const>: integer = string.unpack("<I4", table.concat(waiting))
        want = 4 + length
      end
      if want > 4 and have >= want then return table.concat(waiting) end
    end
  end
end

--- Sends `reply` after its length: a byte, 0 for a value, 1 for a Failure, 2 for an error that was raised and 3 for a call of a function of
--- JavaScript, and then it.
local function send(reply: string)
  local all = string.pack("<I4", #reply) .. reply
  local at = 1
  while at <= #all do
    at = at + assert(sys.write(fd, all:sub(at, at + CHUNK - 1)))
  end
end

--- The answer to the call that `r` reads, after the number `at` of it.
local function answer(at: integer, r: Wire.Reader): string
  local call = known[at + 1]
  if call == nil then return "\2no such call" end
  local out: mut {string} = { "\0" }
  local ran, why = pcall(call, r, out)
  if not ran then return "\2" .. tostring(why) end
  if why ~= nil then return "\1" .. why.kind .. "\0" .. tostring(why) end
  return table.concat(out)
end

--- Calls the function that JavaScript knows by `id` with what `given` holds, and gives what reads its answer. Before it answers it may itself
--- call cosmic, which is done here. Raises what it threw.
--- @entry the glue that [`js.glue`] writes
function Answer.ask(id: integer, given: {string}): Wire.Reader
  -- Asked before the call is sent, as nothing would then wait for its answer.
  if not coroutine.isyieldable() then
    error("a function of JavaScript cannot be called from here")
  end
  send("\3" .. string.pack("<i8", id) .. table.concat(given))
  while true do
    local text = receive()
    if text == nil then error("JavaScript is gone") end
    local r = Wire.reader(text)
    local at = Wire.count(r)
    if at == GIVEN then
      if Wire.byte(r) == 0 then return r end
      error(Wire.string(r), 0)
    end
    send(answer(at, r))
  end
end

--- Answers until the stream ends. A call and its answer each come after their length, 4 bytes little-endian.
--- @entry the program that [`js.glue`] writes
function Answer.serve(calls: {Answer.Call})
  fd = assert(sys.open("/dev/url/js:", sys.O_RDWR, 0))
  for _, call in ipairs(calls) do
    known[#known + 1] = call
  end
  while true do
    local text = receive()
    if text == nil then return end
    local r = Wire.reader(text)
    send(answer(Wire.count(r), r))
  end
end

return Answer
