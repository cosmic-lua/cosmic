--- Internal: a terminal that does not show what is typed, for [`cosmic.terminal`] and `read -s` of the shell.
---
--- [`Unseen.hold`] stops the echo until what it returns is closed. The keys of a line, and Ctrl-C, stay the work of the
--- terminal. A web page has a field of its own for a password: the page puts it there while the stream `hidden:` is open,
--- and the line comes as any other does.

local type Connection = require("internal.cosmic.connection")
local Failure = require("cosmic.failure")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type Signal = require("cosmic.signal")
local Wasm = require("internal.cosmic.wasm")
local sys = require("cosmic.sys")

--- How long a task waits for a key before it looks for a signal, which ends no wait of a task.
local LOOK_NS <const> = 100000000

--- An input, which is a terminal that shows nothing of what is typed, or none.
local class Held
  fd: integer
  --- Whether it is a terminal.
  terminal: boolean
  --- What the terminal was, or nil in a page.
  before?: string
  page?: Connection.Conn

  --- The next byte, and none behind it; false at the end of the input. It fails once `guard` has caught a signal.
  function byte(self, guard?: Signal.Guard): (string | false) | (nil, Failure)
    while true do
      local ready, late = Poll.readable(self.fd, if guard ~= nil and Poll.in_task() then LOOK_NS else nil end)
      if ready == nil then
        if late.kind ~= "timeout" then return nil, late end
        if guard ~= nil and guard:cancelled() ~= 0 then
          return nil, Failure.of_words(Poll.INTERRUPTED)
        end
      else
        local got, _, errno = sys.read(self.fd, 1)
        if got == "" then return false end
        if got ~= nil then return got end
        if errno ~= sys.EAGAIN and errno ~= sys.EINTR then return nil, Failure.system(errno) end
      end
    end
  end

  function __close(self)
    local before, page = self.before, self.page
    if before ~= nil then local _, _ = sys.tcsetattr(self.fd, before) end
    if page ~= nil then local _, _ = page:close() end
  end
end

local record Unseen
  type Held = Held
end

--- The input `fd`, which shows nothing of what is typed until what this returns is closed, where it is a terminal. With
--- `keys` each key comes as it is typed, and not at Enter. The caller holds a [`Signal.guard`], so that no signal ends the
--- program before the terminal is as it was.
function Unseen.hold(fd: integer, keys?: boolean): (Held) | (nil, Failure)
  if Wasm.here then
    -- The page alone knows whether a terminal gives the input, and has its field there once this is open.
    local page: Connection.Conn? = nil
    if fd == 0 then page = Pages.connect("hidden:") end
    if page == nil and Proc.tty(fd) then
      return nil, Failure.new("this host cannot hide what is typed")
    end
    return { fd = fd, terminal = page ~= nil, before = nil, page = page }
  end
  if not Proc.tty(fd) then return { fd = fd, terminal = false, before = nil, page = nil } end
  local before, _, errno = sys.tcgetattr(fd)
  if before == nil then return nil, Failure.system(errno) end
  local silent, _, refused = sys.tcsilent(fd, if keys == true then "keys" else "line" end)
  if not silent then return nil, Failure.system(refused) end
  return { fd = fd, terminal = true, before = before, page = nil }
end

return Unseen
