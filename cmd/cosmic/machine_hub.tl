--- The sockets of `cosmic machine`, by name, for a page and for each listener of `--to` (doc/guides/host.md). The names
--- are those of `--socket` and of the sockets folder, `~/.local/state/cosmic-host/sockets`: a program of this user that
--- listens at `NAME.sock` there gives the socket `NAME`, for as long as it listens. The hub only carries bytes: a machine
--- for the page is one more socket, such as `cosmic machine --listen computer.sock`.
---
--- A listener of `--to` gets lines of JSON. The hub begins with `{"offers": ["proxy"]}`, and sends the names again each
--- time that they change. To open a name, the listener sends `{"open": "ID", "name": "proxy"}`. The hub then makes a new
--- connection to it that begins with `{"opened": "ID"}`, and after that line the bytes are those of the socket. Or it
--- sends `{"refused": "ID", "error": "why"}`. doc/guides/host.md has the rules for names and IDs.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")

--- The most bytes in one line.
local PIECE <const> = 1 << 16
--- The most bytes in a name or an ID.
local LONGEST <const> = 64
--- How often a listener of `--to` learns new names, and tries again to connect.
local AGAIN <const> = Clock.seconds(1)

--- Sends `value` as one line.
local function send(conn: Net.Conn, turn: Poll.Lock, value: any): boolean
  if turn:acquire() == nil then return false end
  local _ <close> = Defer.new(function() turn:release() end)
  return conn:write(assert(Json.encode_any(value)) .. "\n") ~= nil
end

--- Reads one line, a byte at a time, so that the bytes after it stay for the socket.
local function line(conn: Net.Conn): {string: Json.Value}?
  local bytes: mut {string} = {}
  while #bytes < PIECE do
    local got, _ = conn:read(1)
    if got == nil or got == false then return nil end
    if got == "\n" then return (Json.decode_object(table.concat(bytes))) end
    bytes[#bytes + 1] = got
  end
  return nil
end

--- Returns the ID in `value`, or nil if it is not a string of 1 to 64 bytes.
local function id_of(value?: Json.Value): string?
  local id = Json.string_of(value)
  return if id ~= nil and #id >= 1 and #id <= LONGEST then id else nil end
end

--- Returns nil if the folder of `path` belongs to this user and its group and others cannot write to it, so that only
--- this user can listen there. Returns a Failure if not.
local function unsafe(path: string): Failure?
  local folder = Fs.dirname(path)
  local st, why = Fs.stat(folder)
  if st == nil then return why end
  if st.uid ~= sys.getuid() then return Failure.new("owned by another user", folder) end
  if (st.mode & 0x12) ~= 0 then return Failure.new("writable by its group or others", folder) end
  return nil
end

--- Carries the bytes between `one` and `other` until both directions have ended.
local function join(one: Net.Conn, other: Net.Conn)
  local function copy(from: Net.Conn, to: Net.Conn)
    if Stream.copy(from, to) ~= nil then
      local _, _ = to:shutdown("write")
    else
      local _, _ = from:close()
      local _, _ = to:close()
    end
  end
  local there = Poll.spawn(function() copy(other, one) end)
  local _ <close> = Defer.new(function() there:cancel() end)
  copy(one, other)
  local _, _ = there:join()
end

local class Hub
  --- The tasks of the hub, which `stop` ends.
  tasks: mut {Poll.Task: true}

  --- Runs `does` as a task of the hub.
  function spawn(self, does: function())
    local task: Poll.Task? = nil
    task = Poll.spawn(function()
      local _ <close> = Defer.new(function()
        local ended = task
        if ended ~= nil then self.tasks[ended] = nil end
      end)
      does()
    end)
    if not task:has_ended() then self.tasks[task] = true end
  end

  --- Returns the names of all sockets, sorted.
  function names(self): {string}
    local out: mut {string} = {}
    for name in pairs(Machine.sockets()) do
      out[#out + 1] = name
    end
    table.sort(out)
    return out
  end

  --- Returns whether there is a socket `name`.
  function knows(self, name: string): boolean
    return Machine.sockets()[name] ~= nil
  end

  --- Connects to the socket `name`.
  function reach(self, name: string): (Net.Conn) | (nil, Failure)
    local path = Machine.sockets()[name]
    if path == nil then return nil, Failure.new("there is no socket " .. name) end
    return Net.connect(Net.unix(path))
  end

  --- Opens the socket `name` for the listener at `to`, which asked for it as `number` on `control`.
  function opens(self, to: string, number: string, name: string, control: Net.Conn, turn: Poll.Lock)
    local there, why = self:reach(name)
    if there == nil then
      local _ = send(control, turn, { refused = number, error = why.message })
      return
    end
    local _ <close> = Defer.new(function() local _, _ = there:close() end)
    if unsafe(to) ~= nil then return end
    local conn, _ = Net.connect(Net.unix(to))
    if conn == nil then return end
    local _ <close> = Defer.new(function() local _, _ = conn:close() end)
    if conn:write(assert(Json.encode_any({ opened = number })) .. "\n") == nil then return end
    join(conn, there)
  end

  --- Offers the names of the hub to the listener at `to`, and connects again each time that it goes, until the hub stops.
  function offer(self, to: string)
    self:spawn(function()
      local shown = bare.escape(to, { strict_utf8 = true })
      local told = ""
      while true do
        -- Only this user may listen there, as the listener gets every socket.
        local why = unsafe(to)
        local control: Net.Conn? = nil
        if why == nil then control = Net.connect(Net.unix(to)) end
        local said_why = "cosmic: machine: " .. shown .. " is not safe: " .. (if why ~= nil then why.message else "" end)
        if why ~= nil and told ~= said_why then
          told = said_why
          bare.err(said_why)
        end
        if control ~= nil then
          local _ <close> = Defer.new(function() local _, _ = control:close() end)
          local turn = Poll.lock("machine: outside a task")
          local names = self:names()
          local offered = table.concat(names, " ")
          if send(control, turn, { offers = Json.array(names) }) then
            bare.err("cosmic: machine: " .. shown .. " has " .. offered)
            local watching = Poll.spawn(function()
              while Clock.sleep(AGAIN) ~= nil do
                local now = self:names()
                if table.concat(now, " ") ~= offered then
                  offered = table.concat(now, " ")
                  if not send(control, turn, { offers = Json.array(now) }) then return end
                  bare.err("cosmic: machine: " .. shown .. " has " .. offered)
                end
              end
            end)
            local _ <close> = Defer.new(function() watching:cancel() end)
            while true do
              local said = line(control)
              if said == nil then break end
              local number, name = id_of(said["open"]), Json.string_of(said["name"])
              if number ~= nil and name ~= nil then
                self:spawn(function() self:opens(to, number, name, control, turn) end)
              end
            end
            bare.err("cosmic: machine: " .. shown .. " ended")
          end
        end
        if Clock.sleep(AGAIN) == nil then return end
      end
    end)
  end

  --- Offers the names to each listener in `to`.
  function start(self, to: {string})
    for _, one in ipairs(to) do
      self:offer(one)
    end
  end

  --- Ends the tasks of the hub.
  function stop(self)
    for task in pairs(self.tasks) do
      task:cancel()
    end
  end
end

local record machine_hub
  type Hub = Hub
end

--- A hub with the names of `--socket` and of the sockets folder ([`machine_hub.folder`]).
function machine_hub.new(): Hub
  return { tasks = {} }
end

--- Returns the sockets folder, in the state folder of the host of the page, or nil if `env` has no home folder.
function machine_hub.folder(env: function(string): string?): string?
  local home = env("HOME") or ""
  return if home:sub(1, 1) == "/" then home .. "/.local/state/cosmic-host/sockets" else nil end
end

--- Makes the sockets folder `folder` if it is not there. Returns nil and a Failure if it is not private to this user, as
--- each socket in it goes to the page and to each `--to`.
function machine_hub.make(folder: string): (true) | (nil, Failure)
  local made, unmade = Fs.mkdirs(Fs.dirname(folder), 0x1c0)
  if made == nil then return nil, unmade end
  local private, shared = Fs.private_dir(folder)
  if private == nil then return nil, shared end
  return true
end

return machine_hub
