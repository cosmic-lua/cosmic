--- Answers the calls of a page, over the stream `js:calls`.
---
--- The page puts a call on the stream and resumes the program, which runs until all of its tasks wait. A call that waits for nothing is done
--- by the task that reads the stream, and has its answer when that returns. One that may wait, as for the network, is a task of its own, with a
--- number that its answer names, so it holds up no other. [`js/core.js`] is the other end.

local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Wire = require("js.wire")
local sys = require("cosmic.sys")

--- The functions of JavaScript that nothing here holds any more, until JavaScript is told.
local dropped: mut {integer} = {}

--- A function of JavaScript, as cosmic holds it: JavaScript keeps it until this is collected.
local class Lent
  id: integer

  function __gc(self)
    -- A message may be half written now.
    dropped[#dropped + 1] = self.id
  end
end

local record Answer
  type Lent = Lent
  --- One thing that a page can call: it reads what it takes and writes what it gives, or returns why it failed.
  type Call = function(Wire.Reader, mut {string}): Failure?
end

local CHUNK <const> = 1 << 20

--- What a message of JavaScript begins with where it is no call but what a function of JavaScript gave: this, the number of what was asked, and a byte
--- that is 0 for a value and 1 for the words of what it threw.
local GIVEN <const> = 0xFFFFFFFF
--- What is added to the number of a function whose call may wait.
local WAITS <const> = 1 << 31

--- What was asked of JavaScript, until its answer is here.
local record Asked
  arrived: Poll.Notifier
  mut answer?: Wire.Reader
end

--- The stream and what can be called, once [`Answer.serve`] runs.
local fd = -1
local known: mut {Answer.Call} = {}
--- What was read of the stream after the last message.
local more = ""
--- The call that each task of one does, by its coroutine.
local calling: mut {Coroutine: integer} = setmetatable({}, { __mode = "k" })
--- The coroutine that reads the stream, and does the calls that wait for nothing.
local reader: Coroutine? = nil
--- What was asked of JavaScript and has no answer yet, by its number, and the last one.
local asks: mut {integer: Asked} = {}
local asked = 0

--- The next message, after its length, or nil where the stream ended.
local function receive(): string?
  local waiting: mut {string} = { more }
  local have, want = #more, 4
  while true do
    if want == 4 and have >= 4 then
      local length <const>: integer = string.unpack("<I4", table.concat(waiting))
      want = 4 + length
    end
    if want > 4 and have >= want then
      local all = table.concat(waiting)
      more = all:sub(want + 1)
      return if have == want then all else all:sub(1, want) end
    end
    -- Asked first, as nothing is there but where the page put more than one message.
    assert(Poll.readable(fd))
    local got, trouble, errno = sys.read(fd, CHUNK)
    if got == nil then
      if errno ~= sys.EAGAIN then error(trouble) end
    elseif got == "" then
      return nil
    else
      waiting[#waiting + 1] = got
      have = have + #got
    end
  end
end

--- Sends, after its length, `form`, which is 0 for the value that the call `id` gave, 1 for a Failure, 2 for an error that was raised, 3 for a
--- call of a function of JavaScript and 4 for one that nothing here holds, and `reply`. It does not wait, so nothing comes between its parts.
local function send(form: integer, id: integer, reply: string)
  while true do
    local gone = table.remove(dropped)
    if gone == nil then break end
    assert(sys.write(fd, string.pack("<I4BI4i8", 13, 4, 0, gone)))
  end
  local all = string.pack("<I4BI4", #reply + 5, form, id) .. reply
  local at = 1
  while at <= #all do
    at = at + assert(sys.write(fd, all:sub(at, at + CHUNK - 1)))
  end
end

--- Answers the call `id`, which `r` reads, after the number `at` of what it calls.
local function answer(at: integer, id: integer, r: Wire.Reader)
  local call = known[at + 1]
  if call == nil then
    send(2, id, "no such call")
    return
  end
  local out: mut {string} = {}
  local ran, why = pcall(call, r, out)
  if not ran then
    send(2, id, tostring(why))
  elseif why ~= nil then
    send(1, id, why.kind .. "\0" .. tostring(why))
  else
    send(0, id, table.concat(out))
  end
end

--- The functions that call each other here.
local record Messages
end

--- The function that JavaScript knows by `id`.
--- @entry the glue that [`js.glue`] writes
function Answer.lent(id: integer): Answer.Lent
  local lent: Lent = { id = id }
  return lent
end

--- Calls the function `lent` of JavaScript with what `given` holds, and gives what reads its answer. Raises what it threw. `tells` is of one that
--- gives nothing.
--- @entry the glue that [`js.glue`] writes
function Answer.ask(lent: Answer.Lent, given: {string}, tells: boolean): Wire.Reader
  -- Asked before the call is sent, as nothing would then wait for its answer.
  if not Poll.in_task() then
    error("a function of JavaScript cannot be called from here")
  end
  asked = asked % 0xFFFFFFFF + 1
  local number, one: integer, Asked = asked, { arrived = Poll.notifier() }
  asks[number] = one
  local _ <close> = Defer.new(function() asks[number] = nil end)
  -- 0 is a task that no call is: one that the library began, which may go on after the call.
  send(3, number, string.pack("<I4i8", calling[coroutine.running()] or 0, lent.id) .. table.concat(given))
  while true do
    local r = one.answer
    if r ~= nil then
      if Wire.byte(r) == 0 then return r end
      error(Wire.string(r), 0)
    end
    if coroutine.running() == reader then
      -- What the function calls before it gives anything is done here.
      local text = receive()
      if text == nil then error("JavaScript is gone") end
      Messages.take(text)
    else
      local ok, why = one.arrived:wait()
      if ok == nil then
        -- A task of the library that was only telling the page something, as a node that closes: what it raised, nobody would take.
        if tells and calling[coroutine.running()] == nil then
          return Wire.reader(string.pack("<I4", 0))
        end
        error(tostring(why), 0)
      end
    end
  end
end

--- Does what a message says.
function Messages.take(text: string)
  local r = Wire.reader(text)
  local at = Wire.count(r)
  local id = Wire.count(r)
  if at == GIVEN then
    local one = asks[id]
    -- None where the task that asked was ended.
    if one ~= nil then
      one.answer = r
      one.arrived:notify_all()
    end
  elseif (at & WAITS) == 0 then
    local own = coroutine.running()
    local around = calling[own] or 0
    calling[own] = id
    answer(at, id, r)
    calling[own] = around
  else
    local _ = Poll.spawn(function()
      calling[coroutine.running()] = id
      answer(at & ~WAITS, id, r)
    end)
  end
end

local function read_calls()
  reader = coroutine.running()
  while true do
    local text = receive()
    if text == nil then return end
    Messages.take(text)
  end
end

--- Answers until the program ends. A call and its answer each come after their length, 4 bytes little-endian.
--- @entry the program that [`js.glue`] writes
function Answer.serve(calls: {Answer.Call})
  fd = assert(sys.open("/dev/url/js:calls", sys.O_RDWR, 0))
  local stuck <const>: integer = assert(sys.open("/dev/url/js:stuck", sys.O_RDWR, 0))
  for _, call in ipairs(calls) do
    known[#known + 1] = call
  end
  Poll.run(function()
    while true do
      local task = Poll.spawn(read_calls)
      -- The page writes there where a call that is to wait for nothing waits: it is given up, and another task reads.
      assert(Poll.readable(stuck))
      local _, _, _ = sys.read(stuck, CHUNK)
      -- What a handler of it raises is no trouble of the next one.
      local _, _ = pcall(function() task:kill() end)
    end
  end)
end

return Answer
