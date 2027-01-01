--- Internal: test connections for [`Http.Options.script`]. Each accepts whatever is written to it and reads as one
--- canned reply, with no socket and no peer.

local Connection = require("internal.cosmic.connection")
local Failure = require("cosmic.failure")
local type Net = require("cosmic.net")
local type Stream = require("cosmic.stream")

--- What a script's connections share.
local class Script
  --- The canned replies, one per connection.
  replies: {string}
  --- How many are taken.
  mut opened: integer
  --- What was written, to every connection in turn.
  mut written: mut {string}

  --- Returns everything written to the connections so far.
  function sent(self): string
    return table.concat(self.written)
  end
end

--- One connection of a script, which [`Connection.over`] carries.
local class Scripted is Connection.Carrier
  script: Script
  --- What is left of the reply.
  mut rest: string
  mut open: boolean
  skip?: function(Scripted, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if not self.open then return nil, Failure.new("the connection is closed") end
    local rest = self.rest
    if rest == "" then return false end
    local most = max_bytes or (64 * 1024)
    self.rest = rest:sub(most + 1)
    return rest:sub(1, most)
  end

  function write(self, data: string): (true) | (nil, Failure)
    if not self.open then return nil, Failure.new("the connection is closed") end
    local written = self.script.written
    written[#written + 1] = data
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.open = false
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end

  function shutdown(self, _: Stream.Shutdown): (true) | (nil, Failure)
    return true
  end

  function set_timeout(self, _: integer?)
  end

  function peer(self): (Net.Address) | (nil, Failure)
    return nil, Failure.new("a script has no peer")
  end

  function address(self): (Net.Address) | (nil, Failure)
    return nil, Failure.new("a script has no address")
  end

  function peer_user(self): (integer) | (nil, Failure)
    return nil, Failure.new("a script has no peer")
  end

  function peer_process(self): (integer) | (nil, Failure)
    return nil, Failure.new("a script has no peer")
  end

  function gone(self): boolean
    return not self.open
  end

  function wait_gone(self, _?: integer): (true) | (nil, Failure)
    return nil, Failure.new("a script's connection has no peer to wait for")
  end
end

local record Scripts
  type Script = Script
end

--- Creates a script from `replies`, starting at index `first`.
function Scripts.new(replies: {string}, first: integer): Script
  return { replies = { table.unpack(replies, math.max(first, 1)) }, opened = 0, written = {} }
end

--- Returns the next connection of `script`, or nil and a failure once every reply is taken.
function Scripts.connect(script: Script): (Net.Conn) | (nil, Failure)
  local reply = script.replies[script.opened + 1]
  if reply == nil then
    return nil, Failure.new("opts.script has no reply left for another connection")
  end
  script.opened = script.opened + 1
  local carrier: Scripted = { script = script, rest = reply, open = true, skip = nil }
  return Connection.over(carrier)
end

return Scripts
