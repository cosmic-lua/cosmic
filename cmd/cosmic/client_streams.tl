--- The standard streams of a command that serves a client while its tasks run, such as `cosmic machine --screen` and `cosmic keys serve`.

local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Wasm = require("internal.cosmic.wasm")
local sys = require("cosmic.sys")

--- Standard input, read only when a read does not wait. The other tasks keep running meanwhile, and the
--- descriptor, which others may share, keeps its mode.
local class Requests is Stream.Reader
  input: Stream.Reader

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local ready, why = Poll.readable(0)
    if ready == nil then return nil, why end
    return self.input:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure) return self.input:close() end
end

--- The most bytes that a write takes with no wait once there is room: what a pipe does on every system (PIPE_BUF), or any
--- size where descriptors never block, as in a page, which gets its long texts much sooner then.
local PIECE <const> = if Wasm.here then 64 << 10 else 512 end

--- Standard output, written only when a write does not wait, so a slow client stops no request.
local class Events is Stream.Writer
  output: Stream.Writer
  --- Whether this program ends, after which no one needs to read.
  mut over: boolean

  function write(self, bytes: string): (true) | (nil, Failure)
    for at = 1, #bytes, PIECE do
      -- Checked before and after the wait, because a signal wakes only a wait that has already begun.
      if not self.over then
        local ready, why = Poll.writable(1)
        if ready == nil then return nil, why end
      end
      if self.over then return nil, Failure.new("the program ends") end
      local put, trouble = self.output:write(bytes:sub(at, at + PIECE - 1))
      if put == nil then return nil, trouble end
    end
    return true
  end

  function close(self): (true) | (nil, Failure) return self.output:close() end

  function abort(self): (true) | (nil, Failure) return self.output:abort() end
end

local record ClientStreams
  type Requests = Requests
  type Events = Events
end

--- Returns standard input.
function ClientStreams.requests(): Requests
  return { input = Stream.from_fd(0), skip = nil }
end

--- Returns standard output.
function ClientStreams.events(): Events
  return { output = Stream.to_fd(1), over = false }
end

--- How many bytes the key of an encrypted file has.
local KEY <const> = 32

--- Reads the next key, that of `what`, from `requests`. It is not in a variable or an argument, which other programs can read.
function ClientStreams.key(requests: Requests, what: string): (string) | (nil, Failure)
  -- On Linux another program of the same user could open the input by /proc, and take the key, as in [`Machine.host`].
  local _, _ = sys.dumpable(0)
  local bytes, unread = Stream.read_exact(requests, KEY)
  if bytes == nil then return nil, Failure.new("no key of " .. what .. ": " .. unread.message) end
  return bytes
end

return ClientStreams
