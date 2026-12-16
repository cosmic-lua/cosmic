--- A held program's standard streams, this process's own, relayed where the program may not be handed them as they
--- are ([`Child.start`] refuses them):
---
--- * A terminal goes through the pty relay ([`TermRelay.run`]): the program gets a pty of its own, never the
---   caller's terminal, whose input it could push into. This holds for every policy.
--- * Under a policy that promises "nest", a regular file open for reading or writing alone (`> out.txt`,
---   `< in.txt`) goes through a pipe, which this process copies to or from the file while it waits on the program:
---   with Landlock given up, the program could reopen the file through /proc/self/fd for what it was not opened for.
---   Each stream gets a pipe of its own, so `> f 2>&1` keeps each stream's order but not their order between them.
--- * A pipe, a socket, a device and a file open for both are the program's as they are. A directory is refused, as
---   [`Child.start`] refuses it, and descriptors above 2 are handed only as the start's `fds` names them.
---
--- The copy needs no other process, so any program can run one, a `cosmic build` one included. Once the program has
--- ended, its outputs are copied until every holder of the pipe's other end has closed it: a descendant that left the
--- program's process group, holding its output, keeps the run from returning. Its input is copied no further.
---
--- SIGHUP, SIGINT and SIGTERM sent to this process are passed on to the program, which decides what they mean (a session
--- stops a tool, and goes on); a second one ends it. The run ends with the program, and returns its [`Child.Result`].
---
---     local HeldRun = require("cosmic.sandbox.held_run")
---     local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { profile = "system" }, { calls = "nest" } } }
---     local result = assert(HeldRun.run({ "/bin/echo", "hi" }, { policy = policy, timeout_ns = Child.FOREVER }))
---     print(result.code) -- 0
--- @public

local Child = require("cosmic.child")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Signal = require("cosmic.signal")
local TermRelay = require("cosmic.sandbox.term_relay")
local sys = require("cosmic.sys")
local process = require("internal.cosmic.process")

local record HeldRun
  --- The options of [`HeldRun.run`] beside the start's own.
  record Options
    --- Called at each turn of the run's loop: where a standard stream is a terminal, what it returns is written to the
    --- terminal beside the program's output ([`TermRelay.Terminal`] `tick`); where none is, it is called at least every 20 ms
    --- while the program runs, and whenever a copied stream moves, and what it returns is dropped, there being no terminal to speak to. Nil for none.
    tick?: function(): string
    --- False to start the program's pty with canonical input and echo off, keys reaching it at once
    --- ([`TermRelay.Terminal`] `cooked`); a terminal's run only.
    cooked?: boolean
  end
end

--- How often a run with no terminal looks for its program's end and a signal to pass on.
local POLL_NS <const> = 20 * 1000000

--- Whether this process's descriptor `fd` may be handed as it is to a child that promises nest: not a regular file
--- opened for less than reading and writing, which the child could open again for more through /proc/self/fd.
local function handable(fd: integer): boolean
  local st, _ = sys.fstat(fd)
  if st == nil or st.kind ~= "file" then return true end
  local info, _ = Fs.read("/proc/self/fdinfo/" .. tostring(fd))
  local flags = if info ~= nil then info:match("flags:%s*(%d+)") else nil end
  local mode = if flags ~= nil then (math.tointeger(tonumber(flags, 8)) or 0) & 3 else 0 end
  return mode == 2
end

--- The most bytes moved at a time, and the most one copy moves in a turn before the loop goes on.
local CHUNK <const> = 65536
local MOST_TURN <const> = 16 * CHUNK

--- One standard stream the program may not hold, copied through a pipe: `ours` is this process's end of it,
--- non-blocking, and `stream` the stream (0, 1 or 2), a regular file, which never waits. Standard input is read from
--- the file and written to the pipe (`inward`); an output is read from the pipe and written to the file. `pending` is
--- what was read and not yet written. A copy whose pipe or file is done is closed (`open` false).
local record Copy
  inward: boolean
  ours: integer
  stream: integer
  mut pending: string
  mut open: boolean
end

--- Closes `copy`'s end of its pipe: the program reads the end of its input, or a write to an output fails.
local function close_copy(copy: Copy)
  if not copy.open then return end
  copy.open = false
  copy.pending = ""
  local _, _ = sys.close(copy.ours)
end

--- Writes all of `data` to the regular file `fd`: false where a write failed.
local function put(fd: integer, data: string): boolean
  local at = 1
  while at <= #data do
    local count, _, errno = sys.write(fd, data:sub(at))
    if count == nil then
      if errno ~= sys.EINTR then return false end
    else
      at = at + count
    end
  end
  return true
end

--- Moves what `copy` can without waiting, at most [`MOST_TURN`] bytes.
local function step(copy: Copy)
  local moved = 0
  while copy.open and moved < MOST_TURN do
    if copy.inward then
      if copy.pending == "" then
        local data, _, errno = sys.read(copy.stream, CHUNK)
        if data == nil and errno == sys.EINTR then continue end
        -- The input's end, or a read that failed: the program reads the end of its input.
        if data == nil or data == "" then
          close_copy(copy)
          break
        end
        copy.pending = data
      end
      local count, _, errno = sys.write(copy.ours, copy.pending)
      if count == nil then
        if errno == sys.EAGAIN then break end
        -- EPIPE: the program has closed its input, or ended.
        if errno ~= sys.EINTR then
          close_copy(copy)
          break
        end
      else
        moved = moved + count
        copy.pending = copy.pending:sub(count + 1)
        if copy.pending ~= "" then break end
      end
    else
      local data, _, errno = sys.read(copy.ours, CHUNK)
      if data == nil then
        if errno == sys.EAGAIN then break end
        if errno ~= sys.EINTR then
          close_copy(copy)
          break
        end
      elseif data == "" then
        close_copy(copy)
        break
      else
        moved = moved + #data
        -- A file that takes no more: the program's next write fails, as it would on the file.
        if not put(copy.stream, data) then
          close_copy(copy)
          break
        end
      end
    end
  end
end

--- What `copy` waits for: its descriptor and the poll events, or -1 and 0 once it is done.
local function wants(copy: Copy): integer, integer
  if not copy.open then return -1, 0 end
  return copy.ours, if copy.inward then sys.POLLOUT else sys.POLLIN end
end

--- The plumbing of a run: what its program is given for each standard stream, the copies through a pipe of each it
--- may not hold, and the program's ends of those pipes, which this process keeps until the program has ended.
local record Plumbing
  streams: mut {integer: integer}
  copies: mut {Copy}
  mut kept: mut {integer}
end

--- Closes the program's ends this process kept: an output's pipe ends once the program and what it left behind have
--- closed theirs.
local function release(plumbing: Plumbing)
  for _, fd in ipairs(plumbing.kept) do
    local _, _ = sys.close(fd)
  end
  plumbing.kept = {}
end

--- Ends `plumbing` once the program has ended: its input is copied no further, and each output is copied to its
--- pipe's end.
local function unplumb(plumbing: Plumbing)
  release(plumbing)
  for _, copy in ipairs(plumbing.copies) do
    if copy.inward then close_copy(copy) end
  end
  while true do
    local fds: mut {integer} = {}
    local events: mut {integer} = {}
    local open: mut {Copy} = {}
    for _, copy in ipairs(plumbing.copies) do
      local fd, wanted = wants(copy)
      if wanted ~= 0 then
        fds[#fds + 1], events[#events + 1], open[#open + 1] = fd, wanted, copy
      end
    end
    if #open == 0 then break end
    local ready, _, errno = sys.poll(fds, events, -1)
    if ready == nil and errno ~= sys.EINTR then
      for _, copy in ipairs(open) do
        close_copy(copy)
      end
    end
    for number, copy in ipairs(open) do
      if ready ~= nil and (ready[number] or 0) ~= 0 then step(copy) end
    end
  end
end

--- The plumbing of a run under `policy`: where it promises nest, each of this process's standard streams that is a
--- file open for reading or writing alone ([`handable`]) goes through a pipe this process copies; the rest, terminals
--- among them, are the program's as they are. Nil and why where a pipe cannot be made.
local function plumbed(policy?: Sandbox.Policy): Plumbing?, string
  local plumbing: Plumbing = { streams = {}, copies = {}, kept = {} }
  if policy == nil then return plumbing, "" end
  local nests = false
  for _, promise in ipairs(Sandbox.calls(policy)) do
    if promise == "nest" then nests = true end
  end
  if not nests then return plumbing, "" end
  for number = 0, 2 do
    if not handable(number) then
      local inward = number == 0
      -- A write to a pipe whose program has gone fails with EPIPE rather than ending this process.
      if inward then
        local ignored, ignore_why = process.ignore_sigpipe()
        if not ignored then
          release(plumbing)
          return nil, ignore_why
        end
      end
      local ends, why = sys.pipe()
      if ends == nil then
        release(plumbing)
        for _, copy in ipairs(plumbing.copies) do
          close_copy(copy)
        end
        return nil, "a pipe for standard stream " .. tostring(number) .. ": " .. why
      end
      local ours = if inward then ends.writer else ends.reader end
      local theirs = if inward then ends.reader else ends.writer end
      local copy: Copy = { inward = inward, ours = ours, stream = number, pending = "", open = true }
      plumbing.copies[#plumbing.copies + 1] = copy
      plumbing.kept[#plumbing.kept + 1] = theirs
      plumbing.streams[number] = theirs
      local unblocked, unblock_why = sys.set_nonblocking(ours, true)
      if not unblocked then
        release(plumbing)
        for _, made in ipairs(plumbing.copies) do
          close_copy(made)
        end
        return nil, "a pipe for standard stream " .. tostring(number) .. ": " .. unblock_why
      end
    end
  end
  return plumbing, ""
end

--- The two ends of the pipe the relay's decision lines go through, its read end non-blocking, which [`TermRelay.run`]
--- reads.
local function notes_pipe(): {integer}?, string
  local ends, why = sys.pipe()
  if ends == nil then return nil, why end
  local unblocked, unblock_why = sys.set_nonblocking(ends.reader, true)
  if not unblocked then
    local _, _ = sys.close(ends.reader)
    local _, _ = sys.close(ends.writer)
    return nil, unblock_why
  end
  return { ends.reader, ends.writer }, ""
end

--- `argv` started with `start` ([`Child.Options`]) and waited on, with this process's standard streams relayed where
--- they may not be handed as they are (see the module's doc): its [`Child.Result`], or nil and why where it could not
--- start (the message begins "held run: start") or its wait failed ("held run: wait"). `start` names no standard
--- stream, which are this process's own.
---
--- Where a stream is a terminal and the network relay's decision lines go to this process's standard error
--- (`relay_log = "inherit"`), which then is one too, they go through a pipe that [`TermRelay.run`] shows beside the
--- pty's output, not through the pty.
function HeldRun.run(argv: {string}, start: Child.Options, opts?: HeldRun.Options): (Child.Result) | (nil, Failure)
  if start.stdin ~= nil or start.stdout ~= nil or start.stderr ~= nil or start.input ~= nil then
    return nil, Failure.new("held run: start: the program's standard streams are this process's, so its options name none")
  end
  local layered, policy_why = Child.policy_of(start)
  if layered == nil then return nil, Failure.within(policy_why, "held run: start") end
  local policy: Sandbox.Policy? = if layered ~= false then layered else nil end
  local terminal = sys.isatty(0) or sys.isatty(1) or sys.isatty(2)
  -- The relay's decision lines, where they would go to a terminal the relay may not hold.
  local notes: {integer}? = nil
  if terminal and start.relay_log == "inherit" and policy ~= nil and #Sandbox.connects(policy) > 0 and
      sys.isatty(2) then
    local made, why = notes_pipe()
    if made == nil then return nil, Failure.new("held run: start: the relay's log: " .. why) end
    notes = made
  end
  local plumbing, plumb_why = plumbed(policy)
  if plumbing == nil then
    if notes ~= nil then
      for _, fd in ipairs(notes) do
        local _, _ = sys.close(fd)
      end
    end
    return nil, Failure.new("held run: start: " .. plumb_why)
  end
  -- TODO: copy `start` whole, changing its streams and relay_log alone, once a record can be copied with a field
  -- changed: a field Child.Options gains is left out of this copy, and so not given to the start.
  local options: Child.Options = { env = start.env, cwd = start.cwd,
    fds = start.fds, capture_limit = start.capture_limit, process_group = start.process_group,
    ends_with_parent = start.ends_with_parent, timeout_ns = start.timeout_ns, grace_ns = start.grace_ns,
    sandbox = start.sandbox,
    policy = start.policy, layers = start.layers, credentials = start.credentials,
    relay_log = if notes ~= nil then notes[2] else start.relay_log end, tailscale = start.tailscale,
    stdin = plumbing.streams[0], stdout = plumbing.streams[1], stderr = plumbing.streams[2] }
  local tick = if opts ~= nil then opts.tick else nil end
  if terminal then
    local watches: mut {TermRelay.Watch} = {}
    for _, copy in ipairs(plumbing.copies) do
      watches[#watches + 1] = { wants = function(): integer, integer return wants(copy) end,
        ready = function(_: integer) step(copy) end }
    end
    local result, trouble = TermRelay.run(argv, options, { input = 0, output = 1, error = 2, tick = tick,
      cooked = if opts ~= nil then opts.cooked else nil end, watches = watches,
      notes = if notes ~= nil then notes[1] else nil end })
    if notes ~= nil then
      for _, fd in ipairs(notes) do
        local _, _ = sys.close(fd)
      end
    end
    unplumb(plumbing)
    if result == nil then return nil, Failure.new("held run: start: " .. trouble) end
    return result
  end
  local guard, _ = Signal.guard()
  local handle, trouble = Child.start(argv, options)
  if handle == nil then
    if guard ~= nil then local _, _ = guard:close() end
    unplumb(plumbing)
    return nil, Failure.within(trouble, "held run: start")
  end
  local result: Child.Result? = nil
  local why: Failure? = nil
  local signals = 0
  while true do
    local state, wait_trouble = handle:try_wait()
    if state == nil then
      why = wait_trouble
      local _, _ = handle:close()
      break
    end
    if state.finished and state.result ~= nil then
      result = state.result
      break
    end
    if tick ~= nil then local _ = tick() end
    local taken = if guard ~= nil then guard:take() else 0 end
    if taken ~= 0 then
      -- The first is passed on, as a signal sent to the program itself; a second ends it, as TermRelay's does.
      signals = signals + 1
      if signals == 1 then
        local _, _ = handle:stop(taken)
      else
        local _, _ = handle:close()
      end
    end
    local fds: mut {integer} = {}
    local events: mut {integer} = {}
    for _, copy in ipairs(plumbing.copies) do
      local fd, wanted = wants(copy)
      fds[#fds + 1], events[#events + 1] = if wanted ~= 0 then fd else -1 end, wanted
    end
    if #fds == 0 then
      local _, _ = sys.nanosleep(POLL_NS)
    else
      local ready, _ = sys.poll(fds, events, POLL_NS // 1000000)
      for number, copy in ipairs(plumbing.copies) do
        if ready ~= nil and (ready[number] or 0) ~= 0 then step(copy) end
      end
    end
  end
  if guard ~= nil then local _, _ = guard:release() end
  unplumb(plumbing)
  if result == nil then
    return nil, if why ~= nil then Failure.within(why, "held run: wait") else Failure.new("held run: wait: no result") end
  end
  return result
end

return HeldRun
