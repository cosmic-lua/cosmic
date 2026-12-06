--- A held program's standard streams, this process's own, relayed where the program may not be handed them as they
--- are ([`Child.start`] refuses them):
---
--- * A terminal goes through the pty relay ([`TermRelay.run`]): the program gets a pty of its own, never the
---   caller's terminal, whose input it could push into. This holds for every policy.
--- * Under a policy that promises "nest", a regular file open for reading or writing alone (`> out.txt`,
---   `< in.txt`) goes through a FIFO, which a pump copies: with Landlock given up, the program could reopen the file
---   through /proc/self/fd for what it was not opened for. Each stream gets a pump of its own, so `> f 2>&1` keeps
---   each stream's order but not their order between them.
--- * A pipe, a socket, a device and a file open for both are the program's as they are. A directory is refused, as
---   [`Child.start`] refuses it, and descriptors above 2 are not handed at all.
---
--- A pump is this program run with `-e`, so the program running this is cosmic. A pump ends once every holder of its
--- FIFO's other end has: a descendant the program leaves behind, holding its output, keeps the run from returning.
---
--- SIGINT and SIGTERM sent to this process are passed on to the program, which decides what they mean (a session
--- stops a tool, and goes on); the run ends with the program, and returns its [`Child.Result`].
---
---     local HeldRun = require("cosmic.sandbox.held_run")
---     local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { profile = "system" }, { calls = "nest" } } }
---     local result = assert(HeldRun.run({ "/bin/echo", "hi" }, { policy = policy }))
---     print(result.code) -- 0
--- @public

local Child = require("cosmic.child")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Signal = require("cosmic.signal")
local TermRelay = require("cosmic.sandbox.term_relay")
local sys = require("cosmic.sys")

local record HeldRun
  --- The options of [`HeldRun.run`].
  record Options
    --- The policy the program is held to.
    policy: Sandbox.Policy
    --- Its working directory; this process's where nil.
    cwd?: string
    --- Its environment, exactly; this process's where nil.
    env?: {string: string}
    --- Called at each turn of the run's loop: where a standard stream is a terminal, what it returns is written to the
    --- terminal beside the program's output ([`TermRelay.Terminal`] `tick`); where none is, it is called every 20 ms
    --- while the program runs, and what it returns is dropped, there being no terminal to speak to. Nil for none.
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

--- The chunk a pump runs: it copies its standard input to its standard output, to the end of the input or until the
--- output is gone.
local PUMP <const> = 'local Stream = require("cosmic.stream") ' ..
  'local _, _ = Stream.copy(Stream.from_fd(0), Stream.to_fd(1))'

--- A FIFO at `path`, made and opened at both ends, each blocking: its reader and its writer, or nil and why.
local function fifo(path: string): {integer}?, string
  local made, make_why = sys.mkfifo(path, 0x180)
  if not made then return nil, path .. ": " .. tostring(make_why) end
  -- The writer opens at once only where a reader is open, and the reader does without blocking only where it is
  -- told not to: the first reader holds the FIFO open while the two blocking ends are opened.
  local first, first_why = sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK, 0)
  if first == nil then return nil, path .. ": " .. tostring(first_why) end
  local writer, writer_why = sys.open(path, sys.O_WRONLY, 0)
  local reader, reader_why: integer?, string = nil, ""
  if writer ~= nil then reader, reader_why = sys.open(path, sys.O_RDONLY, 0) end
  local _, _ = sys.close(first)
  if writer == nil then return nil, path .. ": " .. tostring(writer_why) end
  if reader == nil then
    local _, _ = sys.close(writer)
    return nil, path .. ": " .. tostring(reader_why)
  end
  return { reader, writer }, ""
end

--- The plumbing of a run: what its program is given for each standard stream, the pumps that copy between a FIFO and
--- a stream it may not hold, and the ends this process keeps until the program has ended.
local record Plumbing
  streams: mut {integer: integer}
  pumps: mut {Child.Handle}
  kept: mut {integer}
end

--- Ends `plumbing`'s pumps' input, so they finish, and waits for them.
local function unplumb(plumbing: Plumbing)
  for _, fd in ipairs(plumbing.kept) do
    local _, _ = sys.close(fd)
  end
  for _, pump in ipairs(plumbing.pumps) do
    local _, _ = pump:wait()
  end
end

--- The plumbing of a run under `policy`: where it promises nest, each of this process's standard streams that is a
--- file open for reading or writing alone ([`handable`]) goes through a FIFO, a pump of this program copying it; the
--- rest, terminals among them, are the program's as they are. Nil and why where a pump cannot start.
local function plumbed(policy: Sandbox.Policy): Plumbing?, string
  local plumbing: Plumbing = { streams = {}, pumps = {}, kept = {} }
  local nests = false
  for _, promise in ipairs(Sandbox.calls(policy)) do
    if promise == "nest" then nests = true end
  end
  if not nests then return plumbing, "" end
  local needs: mut {integer} = {}
  for number = 0, 2 do
    if not handable(number) then needs[#needs + 1] = number end
  end
  if #needs == 0 then return plumbing, "" end
  local program, missing = Proc.executable()
  if program == nil then return nil, "this program: " .. tostring(missing) end
  local dir, dir_why = Fs.mkdtemp("held-run-")
  if dir == nil then return nil, tostring(dir_why) end
  for _, number in ipairs(needs) do
    local ends, why = fifo(dir .. "/" .. tostring(number))
    if ends == nil then
      unplumb(plumbing)
      local _, _ = Fs.remove_tree(dir)
      return nil, why
    end
    local reader, writer = assert(ends[1]), assert(ends[2])
    local inward = number == 0
    local pump, pump_why = Child.start({ program, "-e", PUMP }, { timeout_ns = Child.FOREVER,
      stdin = if inward then number else reader end, stdout = if inward then writer else number end })
    -- The pump holds its end now: this process keeps the program's own until the program has it, and closes the
    -- pump's, so the pump of standard input ends the FIFO when it is done, and the program's writes fail once the pump
    -- of an output is gone.
    local _, _ = sys.close(if inward then writer else reader end)
    local child_end = if inward then reader else writer end
    plumbing.kept[#plumbing.kept + 1] = child_end
    if pump == nil then
      unplumb(plumbing)
      local _, _ = Fs.remove_tree(dir)
      return nil, "a pump of standard stream " .. tostring(number) .. ": " .. tostring(pump_why)
    end
    plumbing.pumps[#plumbing.pumps + 1] = pump
    plumbing.streams[number] = child_end
  end
  local _, _ = Fs.remove_tree(dir)
  return plumbing, ""
end

--- `argv` held to `opts.policy` in `opts.cwd`, to its end, with this process's standard streams relayed where it may
--- not hold them as they are (see the module's doc): its [`Child.Result`], or nil and why where it could not start
--- (the message begins "held run: start") or its wait failed ("held run: wait"). It has no timeout and a process
--- group of its own.
function HeldRun.run(argv: {string}, opts: HeldRun.Options): (Child.Result) | (nil, Failure)
  local plumbing, plumb_why = plumbed(opts.policy)
  if plumbing == nil then return nil, Failure.new("held run: start: " .. plumb_why) end
  local options: Child.Options = { policy = opts.policy, cwd = opts.cwd, env = opts.env, timeout_ns = Child.FOREVER,
    stdin = plumbing.streams[0], stdout = plumbing.streams[1], stderr = plumbing.streams[2] }
  if sys.isatty(0) or sys.isatty(1) or sys.isatty(2) then
    local result, trouble = TermRelay.run(argv, options, { input = 0, output = 1, error = 2, tick = opts.tick,
      cooked = opts.cooked })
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
    local tick = opts.tick
    if tick ~= nil then local _ = tick() end
    local taken = if guard ~= nil then guard:take() else 0 end
    if taken ~= 0 then local _, _ = handle:stop(taken) end
    local _, _ = sys.nanosleep(POLL_NS)
  end
  if guard ~= nil then local _, _ = guard:release() end
  unplumb(plumbing)
  if result == nil then
    return nil, if why ~= nil then Failure.within(why, "held run: wait") else Failure.new("held run: wait: no result") end
  end
  return result
end

return HeldRun
