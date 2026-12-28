--- The file of a mounted volume ([`cosmic.volume`]) that a child's output goes to. The child writes a pipe, and this
--- process writes the file.

local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")

--- How much of an output goes to the file as it comes. A log or another short output keeps its order with what others write
--- to the same file, and is there at once.
local SHORT <const> = 1 << 18
--- How much of a longer one goes to the file at once, and how long it is held for that. Each write there is a transaction, which costs far
--- more than its bytes on the disk of a web page, and a pipe gives a few KB at a time.
local PART <const> = 1 << 20
local WAIT_NS <const> = Clock.ms(100)

local class Sink
  fd: integer
  --- How much came so far.
  mut came: integer
  mut held: mut {string}
  mut size: integer
  --- When what is held is to be written, on the monotonic clock; nil while nothing is.
  mut due?: integer

  --- Writes what is held. Returns whether the file took all of it.
  function flush(self): boolean
    if self.size == 0 then return true end
    local whole = table.concat(self.held)
    self.held, self.size, self.due = {}, 0, nil
    local put, _, _ = sys.write(self.fd, whole)
    return put == #whole
  end

  --- Takes `data` for the file. Returns false where the file did not take all that was to go there now.
  function add(self, data: string): boolean
    self.held[#self.held + 1] = data
    self.size = self.size + #data
    self.came = self.came + #data
    if self.came <= SHORT or self.size >= PART then return self:flush() end
    if self.due == nil then self.due = Clock.monotonic_ns() + WAIT_NS end
    return true
  end

  --- Writes what is held and closes the file. Returns whether the file took all of it.
  function close(self): boolean
    local whole = self:flush()
    local _, _ = sys.close(self.fd)
    return whole
  end
end

local record Sinks
  type Sink = Sink
end

--- A sink that writes the descriptor `fd` and closes it.
function Sinks.new(fd: integer): Sink
  return { fd = fd, came = 0, held = {}, size = 0, due = nil }
end

return Sinks
