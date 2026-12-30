--- The sockets of `cosmic machine`, by name, for a page and for each listener of `--to` (doc/guides/host.md). The names
--- come from `--socket` and from the programs that offer sockets at the socket of the hub. The hub only carries bytes: a
--- machine for the page is one more socket, such as `cosmic machine --listen computer.sock`.
---
--- Each line on a socket of the hub is a JSON object. A connection that begins with `{"offers": ["proxy"]}` is a
--- control: its later lines can offer other names, and its names go when it ends. The first control that offers a name
--- has it. For one who opens the name, the hub sends `{"open": "ID", "name": "proxy"}` there, with a random ID. The
--- program then makes a new connection that begins with `{"opened": "ID"}`, and after that line the bytes are those of
--- the socket. Or it says `{"refused": "ID", "error": "why"}` on the control. A listener of `--to` gets the same lines
--- from the hub, as a program gets them from it. doc/guides/host.md has the rules for names and IDs.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")

--- The most bytes in one line.
local PIECE <const> = 1 << 16
--- How long a program may take to open a socket that it offers, and a new connection to send its first line.
local OPENING <const> = Clock.seconds(20)
--- The most bytes in a name or an ID.
local LONGEST <const> = 64
--- How often a listener of `--to` learns new names, and tries again to connect.
local AGAIN <const> = Clock.seconds(1)

--- One program that offers sockets.
local record Control
  conn: Net.Conn
  --- So that two lines do not mix.
  turn: Poll.Lock
  mut names: {string}
end

--- One who waits for the connection of a socket that a program offers.
local record Waiter
  by: Control
  came: Poll.Notifier
  mut conn: Net.Conn?
  --- Why the program did not open it.
  mut error: string
  mut done: boolean
end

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

--- Returns the names in the array `value` that can be those of a socket: a letter or a digit, and then at most 63 more
--- of those, `.`, `_` or `-`. Returns nil if `value` is not an array.
local function names_of(value?: Json.Value): {string}?
  local all = Json.array_of(value)
  if all == nil then return nil end
  local out: mut {string} = {}
  for _, one in ipairs(all) do
    if one is string and #one <= LONGEST and one:find("^[%w][%w._-]*$") ~= nil then
      out[#out + 1] = one
    end
  end
  return out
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
  --- The controls, each with the names it offers, in the order in which they came.
  controls: mut {Control}
  waiting: mut {string: Waiter}
  --- The tasks of the hub, which `stop` ends.
  tasks: mut {Poll.Task: true}
  mut listener: Net.Listener?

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

  --- Returns the control that offers `name`, the first that came, or nil if none offers it.
  function offerer(self, name: string): Control?
    for _, control in ipairs(self.controls) do
      for _, one in ipairs(control.names) do
        if one == name then return control end
      end
    end
    return nil
  end

  --- Returns the names of all sockets, sorted.
  function names(self): {string}
    local set: mut {string: boolean} = {}
    for name in pairs(Machine.sockets()) do
      set[name] = true
    end
    for _, control in ipairs(self.controls) do
      for _, name in ipairs(control.names) do
        set[name] = true
      end
    end
    local out: mut {string} = {}
    for name in pairs(set) do
      out[#out + 1] = name
    end
    table.sort(out)
    return out
  end

  --- Returns whether there is a socket `name`.
  function knows(self, name: string): boolean
    return Machine.sockets()[name] ~= nil or self:offerer(name) ~= nil
  end

  --- Connects to the socket `name`: by its path, or by the program that offers it.
  function reach(self, name: string): (Net.Conn) | (nil, Failure)
    local path = Machine.sockets()[name]
    if path ~= nil then return Net.connect(Net.unix(path)) end
    local control = self:offerer(name)
    if control == nil then return nil, Failure.new("there is no socket " .. name) end
    -- A random ID, so that no other program can take the connection.
    local number = assert(Oauth.random(16))
    local waiter: Waiter = { by = control, came = Poll.notifier(), conn = nil, error = "the program did not open " .. name, done = false }
    self.waiting[number] = waiter
    local _ <close> = Defer.new(function() self.waiting[number] = nil end)
    if send(control.conn, control.turn, { open = number, name = name }) and not waiter.done then
      local _, _ = waiter.came:wait(OPENING)
    end
    local conn = waiter.conn
    if conn == nil then return nil, Failure.new(waiter.error) end
    return conn
  end

  --- Ends the wait for `number` with `conn`, or with none. Returns false if no one waits for `number` from `by`.
  function came(self, number: string, conn?: Net.Conn, by?: Control, why?: string): boolean
    local waiter = self.waiting[number]
    if waiter == nil or (by ~= nil and waiter.by ~= by) then return false end
    self.waiting[number] = nil
    waiter.conn, waiter.done = conn, true
    if why ~= nil and why ~= "" then waiter.error = why end
    waiter.came:notify_all()
    return true
  end

  --- Reads the first line of a new connection, and makes it a control or gives it to the one who waits for it.
  function greet(self, conn: Net.Conn)
    -- A connection that says nothing holds no task for long.
    conn:set_timeout(OPENING)
    local first = line(conn)
    conn:set_timeout(nil)
    local number = id_of(if first ~= nil then first["opened"] else nil end)
    if number ~= nil then
      if not self:came(number, conn) then local _, _ = conn:close() end
      return
    end
    local _ <close> = Defer.new(function() local _, _ = conn:close() end)
    local names = names_of(if first ~= nil then first["offers"] else nil end)
    if names == nil then return end
    local control: Control = { conn = conn, turn = Poll.lock("machine: outside a task"), names = names }
    table.insert(self.controls, control)
    local _ <close> = Defer.new(function()
      for at, one in ipairs(self.controls) do
        if one == control then
          table.remove(self.controls, at)
          break
        end
      end
      for one, waiter in pairs(self.waiting) do
        if waiter.by == control then self:came(one) end
      end
    end)
    while true do
      local said = line(conn)
      if said == nil then return end
      local offered = names_of(said["offers"])
      if offered ~= nil then control.names = offered end
      local refused = id_of(said["refused"])
      if refused ~= nil then self:came(refused, nil, control, Json.string_of(said["error"])) end
    end
  end

  --- Listens at the Unix socket `path` for programs that offer sockets. Only this user can connect.
  function listen(self, path: string): (true) | (nil, Failure)
    local folder = Fs.dirname(path)
    local made, unmade = Fs.mkdirs(Fs.dirname(folder), 0x1c0)
    if made == nil then return nil, unmade end
    local private, shared = Fs.private_dir(folder)
    if private == nil then return nil, shared end
    local listener, why = Net.listen(Net.unix(path), { mode = 0x180, stale = "replace" })
    if listener == nil then return nil, why end
    self.listener = listener
    self:spawn(function()
      while true do
        local conn, _ = listener:accept()
        if conn == nil then return end
        self:spawn(function() self:greet(conn) end)
      end
    end)
    return true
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

  --- Listens at `at`, and offers the names to each listener in `to`. Tells standard error if it cannot listen, as the
  --- other sockets still work.
  function start(self, at: string, to: {string})
    local listening, why = self:listen(at)
    if listening == nil then
      bare.err("cosmic: machine: no programs can offer sockets at " .. bare.escape(at, { strict_utf8 = true }) .. ": " .. why.message)
    end
    for _, one in ipairs(to) do
      self:offer(one)
    end
  end

  --- Ends the tasks of the hub, its controls and its listener.
  function stop(self)
    local listener = self.listener
    if listener ~= nil then local _, _ = listener:close() end
    for _, control in ipairs(self.controls) do
      local _, _ = control.conn:shutdown("read")
    end
    for task in pairs(self.tasks) do
      task:cancel()
    end
  end
end

local record machine_hub
  type Hub = Hub
end

--- A hub with no names but those of `--socket`.
function machine_hub.new(): Hub
  return { controls = {}, waiting = {}, tasks = {}, listener = nil }
end

--- Returns the socket of the hub, in the state folder of the host of the page, or nil if `env` has no home folder.
function machine_hub.path(env: function(string): string?): string?
  local home = env("HOME") or ""
  return if home:sub(1, 1) == "/" then home .. "/.local/state/cosmic-host/host.sock" else nil end
end

return machine_hub
