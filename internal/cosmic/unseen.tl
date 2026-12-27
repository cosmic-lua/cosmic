--- Internal: a terminal that does not show what is typed, for [`cosmic.terminal`] and `read -s` of the shell.
---
--- [`Unseen.hold`] stops the echo until what it returns is closed. A system's terminal is raw for that time, so
--- [`Held.read`] does the keys of a line itself. A web page has a field of its own for a password: the page puts it there
--- while the stream `hidden:` is open, and the line comes as any other does.

local type Connection = require("internal.cosmic.connection")
local Failure = require("cosmic.failure")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Wasm = require("internal.cosmic.wasm")
local sys = require("cosmic.sys")

--- The last character of a text.
local LAST <const> = "[^\128-\191]?[\128-\191]*$"

--- An input, which is a terminal that shows nothing of what is typed, or none.
local class Held
  fd: integer
  --- Whether it is a terminal.
  terminal: boolean
  --- What the terminal was, or nil in a page.
  before?: string
  page?: Connection.Conn

  --- The next byte, "" at the end of the input.
  function byte(self): (string) | (nil, Failure)
    while true do
      local ready, late = Poll.readable(self.fd)
      if ready == nil then return nil, late end
      local got, _, errno = sys.read(self.fd, 1)
      if got ~= nil then return got end
      if errno ~= sys.EAGAIN and errno ~= sys.EINTR then return nil, Failure.system(errno) end
    end
  end

  --- Sends this process what Ctrl-C does at a terminal that is not raw, with the terminal as it was, since that may end
  --- the process. It goes on where the signal is held or ignored.
  function interrupt(self): (true) | (nil, Failure)
    local before = self.before
    if before == nil then return true end
    local _, _ = sys.tcsetattr(self.fd, before)
    local _, _ = sys.kill(sys.getpid(), sys.SIGINT)
    local raw, _, errno = sys.tcraw(self.fd, "kept")
    if not raw then return nil, Failure.system(errno) end
    return true
  end

  --- What comes up to `mark` and with it, Enter where it is nil and none where it is "", or `count` bytes, whichever is
  --- first. False where the input ended before that. Nothing behind it is taken.
  function read(self, mark?: string, count?: integer): (string | false) | (nil, Failure)
    local stop <const> = mark or "\n"
    local text = ""
    -- An escape that has begun, such as that of an arrow, of which nothing is a part of the text.
    local escape = ""
    while count == nil or #text < count do
      local key, why = self:byte()
      if key == nil then return nil, why end
      if key == "" then
        if text == "" then return false end
        return text
      end
      if key == stop then return text .. key end
      if self.before == nil then
        text = text .. key
      elseif escape ~= "" then
        escape = if escape == "\27" and key:find("[%[O]") ~= nil then key elseif escape ~= "\27" and key:find("[@-~]") == nil then escape else "" end
      elseif key == "\27" then
        escape = key
      elseif key == "\3" then
        local ok, broken = self:interrupt()
        if ok == nil then return nil, broken end
      elseif key == "\4" then
        if text == "" then return false end
      elseif key == "\127" or key == "\8" then
        text = text:gsub(LAST, "")
      elseif key == "\21" then
        text = ""
      elseif key > "\31" or key == "\t" or key == "\n" then
        text = text .. key
      end
    end
    return text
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

--- The input `fd`, which shows nothing of what is typed until what this returns is closed, where it is a terminal.
function Unseen.hold(fd: integer): (Held) | (nil, Failure)
  if Wasm.here then
    -- The page alone knows whether a terminal gives the input, and has its field there once this is open.
    local page: Connection.Conn? = nil
    if fd == 0 then page = Pages.connect("hidden:") end
    return { fd = fd, terminal = page ~= nil, before = nil, page = page }
  end
  if not Proc.tty(fd) then return { fd = fd, terminal = false, before = nil, page = nil } end
  local before, _, errno = sys.tcgetattr(fd)
  if before == nil then return nil, Failure.system(errno) end
  local raw, _, refused = sys.tcraw(fd, "kept")
  if not raw then return nil, Failure.system(refused) end
  return { fd = fd, terminal = true, before = before, page = nil }
end

return Unseen
