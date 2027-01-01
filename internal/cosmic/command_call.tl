--- Internal: runs one command by the files of [`cosmic.child.srv`] at the other end of a connection, for
--- `cosmic tailscale exec`.

local Channel = require("cosmic.channel")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local type Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

--- The most bytes that one read asks for.
local PIECE <const> = 1 << 20

--- How many pieces of the input are read ahead.
local INPUTS <const> = 16

--- What `ID/wait` gives ([`cosmic.child.srv`]).
local record Ended
  pid: integer
  ms: integer
  code?: integer
  signal?: integer
end

local ENDED <const> = Shape.record_of("Ended")

local record command_call
  record Call
    --- The command. `cosmic` as the first word is the cosmic there.
    words: {string}
    --- What the command reads; nil for nothing.
    input?: Stream.Reader
    --- Takes what the command writes to `fd`, 1 or 2. A failure ends the call.
    output: function(fd: integer, bytes: string): (true) | (nil, Failure)
    --- Signals to send the command, by number.
    signals: Channel.Queue<integer>
    --- Called once the command runs, from when on it gets the signals.
    started?: function()
  end
end

--- The fids of a call: the root, and the open files.
local ROOT <const>, CONTROL <const>, ERRORS <const>, TYPED <const>, OUTPUT <const>, WAITS <const> = 0, 1, 2, 3, 4, 5

local type Make = function(tag: integer): string

local function walks(fid: integer, names: {string}): Make
  return function(tag: integer): string return ninep.walk(tag, ROOT, fid, names) end
end

local function opens(fid: integer, flags: integer): Make
  return function(tag: integer): string return ninep.encode(ninep.Tlopen, tag, { fid, flags }) end
end

local function reads(fid: integer, at: integer, count: integer): Make
  return function(tag: integer): string
    return ninep.encode(ninep.Tread, tag, { fid, at, count })
  end
end

local function writes(fid: integer, at: integer, data: string): Make
  return function(tag: integer): string
    return ninep.encode(ninep.Twrite, tag, { fid, at, data })
  end
end

local function lost(errno: integer): boolean
  return errno == sys.ECONNRESET or errno == sys.ECONNREFUSED
end

local function failed(why: string, errno: integer): Failure
  if lost(errno) then
    return Failure.new("the connection ended before the command did")
  end
  return Failure.new(why)
end

--- Runs `call` at the other end of `conn`, in a task of [`Poll.run`], and returns its exit status, as a shell has it. The
--- call closes `conn`, which ends the command if it still runs.
function command_call.run(conn: Net.Conn, call: command_call.Call): (integer) | (nil, Failure)
  local words, unworded = Json.encode(Json.array(call.words))
  if words == nil then return nil, Failure.within(unworded, "the command") end
  local start = "exec " .. words .. "\n"
  -- What is over one message comes there in parts, and a part is not a command.
  if #start > ninep.MSIZE - ninep.LEAST then
    return nil, Failure.new("the command is longer than 1 MiB")
  end
  local session, unmade, unmade_errno = ninep_client.over(conn)
  if session == nil then return nil, failed(unmade, unmade_errno) end
  local function hang_up() session:drop() end
  local _ <close> = Defer.new(hang_up)
  -- Each wait here is a round trip. So all that needs no answer first goes together: this up to the id, and then the rest.
  local greeting = session:send(
    function(tag: integer): string
      return ninep.encode(ninep.Tversion, tag, { ninep.MSIZE, ninep.WORDED })
    end,
    function(tag: integer): string
      return ninep.encode(ninep.Tattach, tag, { ROOT, ninep.NOFID, tostring(session.pid), "", sys.geteuid() })
    end,
    walks(CONTROL, { "clone" }), opens(CONTROL, ninep.O_RDWR), reads(CONTROL, 0, 100))
  local agreed, _, _ = session:all({ greeting[1]! })
  if agreed == nil or agreed:str(2) ~= ninep.WORDED then
    return nil, Failure.new("no machine answers there")
  end
  session.msize = math.min(agreed:int(1), ninep.MSIZE)
  local id, unread, id_errno = session:all(greeting)
  if id == nil then return nil, failed(unread, id_errno) end
  local at = id:str(1):gsub("%s+$", "")
  local most = session.msize - ninep.HEAD

  --- The first failure of a task, which ends the call.
  local trouble: Failure? = nil
  local over = Poll.notifier()
  local status: integer? = nil
  local function fail(why: Failure)
    if status ~= nil then return end
    trouble = trouble or why
    over:notify_all()
  end

  -- `stderr` must be open at the start, or the command's errors are discarded. The server begins these in this order.
  local asked = session:send(walks(ERRORS, { at, "stderr" }), opens(ERRORS, 0), walks(TYPED, { at, "data" }), opens(TYPED, ninep.O_WRONLY),
    walks(OUTPUT, { at, "data" }), opens(OUTPUT, 0), walks(WAITS, { at, "wait" }), opens(WAITS, 0),
    writes(CONTROL, 0, start))
  local outputs = session:send(reads(OUTPUT, 0, most), reads(OUTPUT, 1, most))
  local complaints = session:send(reads(ERRORS, 0, most), reads(ERRORS, 1, most))
  local ends = session:send(reads(WAITS, 0, most))
  local started, unstarted, start_errno = session:all(asked)
  if started == nil then return nil, failed(unstarted, start_errno) end
  local begun = call.started
  if begun ~= nil then begun() end

  --- Gives `call` what the open file `fid` has, whose first reads are sent. What follows an output, or its end, is there without
  --- another round trip, as a read waits for it there meanwhile. A stream has no offsets: that of a read only tells it from the
  --- one before.
  local function follow(number: integer, fid: integer, sent: {ninep_client.Slot})
    local waiting: mut {ninep_client.Slot} = { table.unpack(sent) }
    local count = #sent
    while true do
      local reply, why, errno = session:all({ table.remove(waiting, 1)! })
      if reply == nil then return fail(failed(why, errno)) end
      local bytes = reply:str(1)
      if bytes == "" then return end
      waiting[#waiting + 1] = session:send(reads(fid, count, most))[1]!
      count = count + 1
      local put, unput = call.output(number, bytes)
      if put == nil then return fail(unput) end
    end
  end
  local out, err = Poll.spawn(function() follow(1, OUTPUT, outputs) end), Poll.spawn(function()
    follow(2, ERRORS, complaints)
  end)
  local waiting_input: Channel.Queue<string> = Channel.new({ capacity = INPUTS })
  local reading = Poll.spawn(function()
    local input = call.input
    while input ~= nil do
      local bytes, why = input:read(PIECE)
      -- As its end, the command would take what came for the whole.
      if bytes == nil then return fail(Failure.within(why, "the command's input")) end
      if bytes == false then break end
      local taken, _ = waiting_input:send(bytes)
      if taken ~= true then return end
    end
    waiting_input:close()
  end)
  local typing = Poll.spawn(function()
    local from = 0
    while true do
      local first = waiting_input:receive()
      if first == nil or first == false then break end
      -- All that waits goes in one write, as each takes a round trip.
      local pieces: mut {string} = { first }
      while waiting_input:len() > 0 do
        local more = waiting_input:receive()
        if more == nil or more == false then break end
        pieces[#pieces + 1] = more
      end
      local bytes = table.concat(pieces)
      -- A command that reads no more, or has ended, takes no more. A lost connection is found by the reads.
      local took = true
      for piece = 1, #bytes, most do
        local part = bytes:sub(piece, piece + most - 1)
        local done, _, _ = session:all(session:send(writes(TYPED, from, part)), true)
        took = done ~= nil
        if not took then break end
        from = from + #part
      end
      if not took then break end
    end
    waiting_input:close()
    session:clunk(TYPED, true)
  end)
  local signalling = Poll.spawn(function()
    while true do
      local signal = call.signals:receive()
      if signal == nil or signal == false then return end
      local done, why, errno = session:all(session:send(writes(CONTROL, 0, "signal " .. tostring(signal) .. "\n")), true)
      if done == nil then return fail(failed(why, errno)) end
    end
  end)
  local waiting = Poll.spawn(function()
    local said, unwaited, errno = session:all(ends)
    if said == nil then return fail(failed(unwaited, errno)) end
    local ended, garbled = Shape.decode_into(said:str(1), ENDED.spec)
    if ended == nil then return fail(garbled) end
    for _, task in ipairs({ out, err }) do
      local _, _ = task:join()
    end
    local signal = ended.signal
    status = if signal ~= nil then 128 + signal else ended.code end
    over:notify_all()
  end)

  local cancelled: Failure? = nil
  while status == nil and trouble == nil and cancelled == nil do
    local woken, why = over:wait()
    if woken == nil then cancelled = why end
  end
  local why = trouble or cancelled
  Poll.shielded(function()
    -- First, as a write waits until the command reads, which may be never.
    hang_up()
    for _, task in ipairs({ reading, typing, signalling, waiting, out, err }) do
      task:cancel()
      local _, _ = task:join()
    end
  end)
  if why ~= nil then return nil, why end
  return assert(status)
end

return command_call
