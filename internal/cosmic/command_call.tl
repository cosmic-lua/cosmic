--- Internal: runs one command by the files of [`cosmic.child.srv`] at the other end of a connection, for
--- `cosmic tailscale exec`.

local Channel = require("cosmic.channel")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local type FileTree = require("internal.cosmic.file_tree")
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

local function how(reads: boolean, writes: boolean): FileTree.How
  return { reads = reads, writes = writes, appends = false, empties = false }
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
  local there = ninep_client.over(conn)
  local tree, hang_up = there.tree, there.hang_up
  local function open(path: string, reads: boolean, writes: boolean): (FileTree.Open) | (nil, Failure)
    local file, why, errno = tree:open(path, how(reads, writes))
    if file == nil then return nil, failed(why, errno) end
    return file
  end
  local _ <close> = Defer.new(hang_up)
  local control, unmade, unmade_errno = tree:open("/clone", how(true, true))
  if control == nil then
    if lost(unmade_errno) then return nil, Failure.new("no machine answers there") end
    return nil, Failure.new(unmade)
  end
  local id, unread, id_errno = control:read(0, 100)
  if id == nil then return nil, failed(unread, id_errno) end
  local at = "/" .. id:gsub("%s+$", "")

  --- The first failure of a task, which ends the call.
  local trouble: Failure? = nil
  local over = Poll.notifier()
  local status: integer? = nil
  local function fail(why: Failure)
    if status ~= nil then return end
    trouble = trouble or why
    over:notify_all()
  end

  -- Together, as each takes a round trip. `stderr` must be open at the start, or the command's errors are discarded.
  local files: mut {string: FileTree.Open} = {}
  local function opens(name: string, file: string, reads: boolean): Poll.Task
    return Poll.spawn(function()
      local opened, why = open(at .. "/" .. file, reads, not reads)
      if opened == nil then
        trouble = trouble or why
      else
        files[name] = opened
      end
    end)
  end
  for _, task in ipairs({ opens("errors", "stderr", true), opens("typed", "data", false), opens("output", "data", true), opens("waits", "wait", true) }) do
    local joined, unjoined = task:join()
    if joined == nil then return nil, unjoined end
  end
  local unopened = trouble
  if unopened ~= nil then return nil, unopened end
  local errors, typed, output, waits = files["errors"]!, files["typed"]!, files["output"]!, files["waits"]!
  local started, unstarted, start_errno = control:write(0, start)
  if not started then return nil, failed(unstarted, start_errno) end
  local begun = call.started
  if begun ~= nil then begun() end

  local function follow(fd: integer, file: FileTree.Open)
    local from = 0
    while true do
      local bytes, why, errno = file:read(from, PIECE)
      if bytes == nil then return fail(failed(why, errno)) end
      if bytes == "" then return end
      from = from + #bytes
      local put, unput = call.output(fd, bytes)
      if put == nil then return fail(unput) end
    end
  end
  local out, err = Poll.spawn(function() follow(1, output) end), Poll.spawn(function()
    follow(2, errors)
  end)
  local waiting_input: Channel.Queue<string> = Channel.new({ capacity = INPUTS })
  local reading = Poll.spawn(function()
    local input = call.input
    while input ~= nil do
      local bytes, why = input:read(PIECE)
      -- As its end, the command would take what came for the whole.
      if bytes == nil then return fail(Failure.within(why, "the command's input")) end
      if bytes == false then break end
      local sent, _ = waiting_input:send(bytes)
      if sent ~= true then return end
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
      local took, _, _ = typed:write(from, bytes)
      if not took then break end
      from = from + #bytes
    end
    waiting_input:close()
    local _, _ = typed:close(true)
  end)
  local signalling = Poll.spawn(function()
    while true do
      local signal = call.signals:receive()
      if signal == nil or signal == false then return end
      local sent, why, errno = control:write(0, "signal " .. tostring(signal) .. "\n")
      if not sent then return fail(failed(why, errno)) end
    end
  end)
  local waiting = Poll.spawn(function()
    local text, unwaited, errno = waits:read(0, PIECE)
    if text == nil then return fail(failed(unwaited, errno)) end
    local ended, garbled = Shape.decode_into(text, ENDED.spec)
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
