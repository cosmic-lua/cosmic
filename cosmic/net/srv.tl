--- The network as files, for [`cosmic.directory`], with the names that Plan 9 has for them in `/net`. A program without a
--- client, such as a shell, makes a connection by these files, and it goes through the networks of the program that serves
--- them: a tailnet, a WireGuard tunnel, or the system's own network.
---
---     cat /net/iproute          which network takes which addresses
---     ls /net/tcp               the connections that are there
---     cat /net/tcp/0/remote     what connection 0 leads to
---
--- [`NetSrv.tree`] makes the files for a [`cosmic.net.router.Router`]:
---
---     Poll.run(function()
---       local net <close> = assert(Directory.serve("/net", NetSrv.tree(Router.new({ Router.tailnet{ node = node } }))))
---       assert(Child.run({ "cosmic", "sh", "fetch.sh" }, { timeout_ns = Clock.minutes(1) }))
---     end)
---
--- **tcp/clone** makes a connection each time that a program opens it. The open file is then the `ctl` of the new connection,
--- and a read gives its number N. So this is a connection in `cosmic sh`:
---
---     exec 3<>/net/tcp/clone
---     read n <&3
---     echo 'connect db.example.ts.net!5432' >&3
---     exec 4<>/net/tcp/$n/data
---
--- The connection ends once no program has a file of it open.
---
--- **tcp/N/ctl** takes a command on each line, and the write fails with the reason if the command does:
---
--- - `connect HOST!PORT` connects, and returns once that is done. HOST is a name or an address, and the program that serves
---   looks the name up. It is given up after two minutes.
--- - `hangup` ends the connection, or the `connect` that another program waits for.
---
--- **tcp/N/data** has what the other end sends, and takes what to send. A read waits until there is something, and gives
--- nothing at the end. Read it by one task at a time: a read at the offset of the last one is taken for the same read, whose
--- answer was lost, and gets the same bytes. **tcp/N/local** and **tcp/N/remote** have the addresses of the two ends, as `HOST!PORT`, and
--- **tcp/N/status** has `Closed`, `Syn_sent`, `Established`, or `Close_wait` once the other end sends no more.
---
--- **tcp/N/socket** is for a program on the same computer, which then needs these files no more: a read gives
--- `PATH REMOTE LOCAL`, and who connects to the Unix socket PATH within ten seconds is sent the connection as a socket
--- (`SCM_RIGHTS`). Close this file only after that. [`Net.dial`] uses it, and uses `data` where it cannot.
---
--- **cs** takes `NET!HOST!PORT`, where NET is `tcp` or `net`, and answers with the file to open and what to write to it after
--- `connect`: `/net/tcp/clone HOST!PORT`. PORT is a number. **dns** takes `NAME ip` or `NAME ipv6`, and answers with a line
--- `NAME ip ADDRESS` for each address. The answer comes to who reads from the same open file. A name that one of the networks looks up only as it connects has no answer there.
---
--- **iproute** has a line for each range of addresses or names that a network takes, `RANGE NETWORK`. The line `0.0.0.0/0` is
--- for all others. Plan 9 has more columns there, and takes commands: this file is only read.
---
--- [`Net.dial`], and so each HTTP client, makes its connections by the files of `/net` if another program serves them there.
---
--- A program that can open these files reaches all that the program that serves them does, which includes what listens only at
--- that computer's loopback addresses.
--- @public

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Mounts = require("internal.cosmic.mounts")
local raw = require("internal.cosmic.socket")
local Net = require("cosmic.net")
local Connection = require("internal.cosmic.connection")
local Handoff = require("internal.cosmic.handoff")
local NetProxy = require("cosmic.net.proxy")
local Poll = require("cosmic.poll")
local Router = require("cosmic.net.router")
local Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

--- How long a `connect` can take.
local CONNECT_NS <const> = Clock.minutes(2)
--- How long an answer of `dns` can take.
local LOOKUP_NS <const> = Clock.seconds(30)
--- How often this looks whether a program that sends no more is gone.
local LOOK_NS <const> = Clock.seconds(1)
--- How long a program can take to fetch the socket of a connection.
local FETCH_NS <const> = Clock.seconds(10)

--- What Plan 9 has as the address of a connection that has none.
local NO_ADDRESS <const> = "::!0"
local NOT_CONNECTED <const>: Failure = Failure.new("not connected: write connect HOST!PORT to ctl first")
local GIVEN <const>: Failure = Failure.new("another program has the socket of this connection")

--- The file `README`.
local README <const> = [[
The network of the program that serves this: names, and connections of TCP as files, as in Plan 9's /net.

# Files

    cs                 write tcp!HOST!PORT, then read the file and the address that connect to it
    dns                write NAME ip, or NAME ipv6, then read one line for each address
    iproute            each range of addresses, and the network that takes it
    tcp/clone          opening it makes a connection. Reading it gives the number N of that connection
    tcp/N/ctl          the same file as the open clone: takes connect HOST!PORT and hangup
    tcp/N/data         what the connection receives and sends
    tcp/N/local        the address of this end
    tcp/N/remote       the address of the other end
    tcp/N/status       the state, such as Established
    tcp/N/socket       for a program on the same computer: where it gets the connection itself, once

A connection is there while a program has a file of it open. A write fails with the reason if what it asks for does.

# Examples

In `cosmic sh`, with this at /net. Hold clone open for as long as you use the connection:

    exec 3<>/net/tcp/clone
    read n <&3
    echo 'connect example.com!80' >&3
    cat /net/tcp/$n/remote

A program in Teal needs none of these files: `Net.dial` uses what is at /net by itself.
]]

local record NetSrv
end

--- One connection, which is there while a program has a file of it open.
local class Line
  mut conn?: Net.Conn
  --- Counts each `connect` and `hangup`. A `connect` that finds another number once it is done is not wanted any more.
  mut turn: integer
  --- The task that connects.
  mut dialing?: Poll.Task
  --- How many files of it are open.
  mut holders: integer
  --- What it was connected to.
  mut asked: string
  --- Whether another program has the socket, and uses the connection without these files.
  mut given: boolean
  --- This program's copy of what it sent for a connection that is no socket, which is kept until the other has its own.
  mut sent?: Handoff.Sent
end

--- Returns the host and the port that `text` names as `HOST!PORT`.
local function place(text: string): (string, integer) | (nil, Failure)
  local host, digits = text:match("^([^!%s]+)!(%d+)$")
  local port = if digits ~= nil then math.tointeger(tonumber(digits)) else nil end
  if host == nil or port == nil or port < 1 or port > 65535 then
    return nil, Failure.new("an address is HOST!PORT, with a port from 1 to 65535")
  end
  return host, port
end

--- Returns `address` as Plan 9 writes one.
local function written(address: Net.Address?): string?
  if address == nil or address.kind ~= "tcp" then return nil end
  return tostring(address.host) .. "!" .. tostring(address.port)
end

--- Returns the address of this end of `line`, as its file has it.
local function local_of(line: Line): string
  local conn = line.conn
  local at: Net.Address? = nil
  if conn ~= nil then at = conn:address() end
  return written(at) or NO_ADDRESS
end

--- Returns the address of the other end of `line`, as its file has it.
local function remote_of(line: Line): string
  local conn = line.conn
  local at: Net.Address? = nil
  if conn ~= nil then at = conn:peer() end
  return written(at) or (if line.asked ~= "" then line.asked else NO_ADDRESS end)
end

--- Returns a log that has `text` and no more.
local function answer(text: string): Service.Log
  local log = Service.log()
  log:append(text)
  log:finish()
  return log
end

--- Waits until the program at the other end of `near`, which sends no more, reads no more either. Returns false if this task is
--- cancelled first. Nothing tells of that, so this looks now and then: a write of nothing is refused then.
local function left(near: Net.Conn): boolean
  while near.open do
    local sent, _, errno = raw.send(near.fd, "")
    if sent == nil and errno ~= raw.EAGAIN then return true end
    if Clock.sleep(LOOK_NS) == nil then return false end
  end
  return true
end

--- Carries what `from` has to `to`, and ends that direction. A read that fails ends both.
local function carry(from: Net.Conn, to: Net.Conn)
  local _, why = Stream.copy(from, to)
  if why ~= nil then
    local _, _ = from:close()
    local _, _ = to:close()
    return
  end
  local _, _ = to:shutdown("write")
end

local function nothing(): Service.Log?
  return nil
end

--- Returns the addresses of `name` that `router` uses, one at least.
local function addresses(router: Router, name: string): ({string}) | (nil, Failure)
  local way = router:way(name)
  if Ip.address(way.host) ~= nil then return { way.host } end
  local network = way.network
  if network ~= nil then
    return nil, Failure.new(network.name .. " looks up " .. name .. " only as it connects")
  end
  local found, why = Net.resolve(name, { timeout_ns = LOOKUP_NS })
  if found == nil then return nil, why end
  local out: mut {string} = {}
  for i, one in ipairs(found) do
    out[i] = one.address
  end
  return out
end

--- Returns the text of `iproute`.
local function routes(router: Router): string
  local out: mut {string} = {}
  local rest = "the system's network"
  for _, network in ipairs(router.networks) do
    for _, range in ipairs(network:ranges()) do
      out[#out + 1] = range .. " " .. network.name .. "\n"
    end
    if network:carries_rest() then rest = network.name end
  end
  out[#out + 1] = "0.0.0.0/0 " .. rest .. "\n"
  return table.concat(out)
end

--- Returns the files of the network that `router` has, for [`Directory.serve`]. What no network of it takes goes to the
--- system's own network, so `Router.new({})` gives that alone. This program reaches that network as [`Net.dial`] does: through
--- the proxy that its environment names, which would wait for itself if it dialed by these files.
function NetSrv.tree(router: Router): Service.At
  Mounts.makes_net = true
  local dial = NetProxy.or_direct(router:dialer(), function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    -- These files can be at the `/net` of this program.
    return Net.dial(host, port, { timeout_ns = timeout_ns, direct = true })
  end)
  local lines: mut {string: Line} = {}
  local next_id = 0

  --- Ends the connection of `line`, and a `connect` that runs.
  local function hang_up(line: Line)
    local dialing, conn, sent, given = line.dialing, line.conn, line.sent, line.given
    line.dialing, line.conn, line.sent, line.given = nil, nil, nil, false
    line.turn = line.turn + 1
    if dialing ~= nil then dialing:cancel() end
    if conn ~= nil then
      -- The other program has the same socket, which this ends for it too.
      if given then local _, _ = conn:shutdown("both") end
      local _, _ = conn:close()
    end
    if sent ~= nil then sent:release() end
  end

  --- Lets go of `line`, which has no open file any more.
  local function forget(line: Line)
    local sent, conn = line.sent, line.conn
    if sent ~= nil then
      -- The tasks that carry it close the connection.
      sent:release()
    elseif line.given and conn ~= nil then
      local _, _ = conn:close()
    else
      hang_up(line)
    end
  end

  --- Returns `open`, which counts as a file of `line` until it is closed.
  local function held(id: string, line: Line, open: Directory.Open): Directory.Open
    line.holders = line.holders + 1
    return { read = open.read, write = open.write, close = function(_: boolean): true
      line.holders = line.holders - 1
      if line.holders == 0 then
        lines[id] = nil
        forget(line)
      end
      return true
    end }
  end

  local function connect(line: Line, host: string, port: integer): (true) | (nil, Failure)
    if line.conn ~= nil or line.dialing ~= nil then
      return nil, Failure.new("this connection is in use: open clone for another one")
    end
    local why: Failure? = nil
    line.turn = line.turn + 1
    local mine = line.turn
    local task = Poll.spawn(function()
      local conn, refused = dial(host, port, CONNECT_NS)
      if conn == nil then
        why = refused
        return
      elseif line.turn ~= mine then
        local _, _ = conn:close()
        return
      end
      -- It can wait for as long as its programs do.
      conn:set_timeout(nil)
      line.conn = conn
    end)
    line.dialing, line.asked = task, host .. "!" .. tostring(port)
    local joined, cut = task:join()
    if joined == nil then
      -- Who asked is gone.
      task:cancel()
      if line.turn == mine then line.turn, line.dialing = mine + 1, nil end
      return nil, cut
    end
    if line.turn ~= mine then
      -- Hung up, maybe just after it connected.
      return nil, Failure.new("hung up")
    end
    line.dialing = nil
    if line.conn == nil then return nil, why or Failure.new("the connection was not made") end
    return true
  end

  local function control(id: string, line: Line, how: Directory.How): Directory.Open
    local file = assert(Service.control(function(): string return id .. "\n" end, {
      connect = function(value: string): (true) | (nil, Failure)
        local host, port = place(value)
        if host == nil then return nil, port end
        return connect(line, host, port)
      end,
      hangup = Service.bare(function(_: string): true
        hang_up(line)
        return true
      end),
    })("", ""))
    return held(id, line, assert(file.open!(how)))
  end

  local function data(id: string, line: Line): (Directory.Open) | (nil, Failure)
    local conn = line.conn
    if conn == nil then
      return nil, NOT_CONNECTED
    end
    if line.given then return nil, GIVEN end
    local turn = Poll.lock("a read of data outside a task")
    -- The offset and the bytes of the last read. A read that is not past them did not get them, because it was given up as
    -- they came, and has them again.
    local last_at, last = -1, ""
    return held(id, line, {
      read = function(at: integer, count: integer): (string) | (nil, Failure)
        local mine, ended = turn:acquire()
        if mine == nil then return nil, ended end
        local _ <close> = Defer.new(function() turn:release() end)
        if at >= last_at and at < last_at + #last then
          return last:sub(at - last_at + 1, at - last_at + count)
        end
        local got, why = conn:read(count)
        if got == nil then return nil, why end
        last_at, last = at, if got is string then got else "" end
        return last
      end,
      write = function(bytes: string): (true) | (nil, Failure)
        return conn:write(bytes)
      end,
    })
  end

  --- Sends the connection of `line` to who is at the other end of `channel`.
  local function give(line: Line, conn: Net.Conn, channel: Net.Conn): (true) | (nil, string)
    local deadline = Clock.monotonic_ns() + FETCH_NS
    local socket = conn.socket
    if socket ~= nil and conn.session == nil then
      local sent, why = Handoff.copy(channel.fd, socket:fd(), deadline)
      if sent == nil then return nil, why end
      line.given = true
      return true
    end
    local passed, why = Handoff.pass(channel.fd, deadline)
    if passed == nil then return nil, why end
    line.given, line.sent = true, passed.sent
    local near = Connection.new(passed.mine, nil)
    Poll.spawn(function()
      local sending, receiving = true, true
      local back = Poll.spawn(function()
        carry(near, conn)
        sending = false
        -- The other end may send for ever to a program that is gone.
        if receiving and left(near) then local _, _ = conn:close() end
      end)
      carry(conn, near)
      receiving = false
      if not sending then back:cancel() end
      local _, _ = back:join()
      local _, _ = near:close()
      local _, _ = conn:close()
    end)
    return true
  end

  local function socket(id: string, line: Line): (Directory.Open) | (nil, Failure)
    local conn = line.conn
    if conn == nil then return nil, NOT_CONNECTED end
    if Wasm.here then return nil, Failure.new("there are no sockets to give here") end
    if line.given then return nil, GIVEN end
    local folder, unmade = Fs.mkdtemp("cosmic-net")
    if folder == nil then return nil, unmade end
    -- The name that the system itself has for it.
    local path = Mounts.first_name(folder) .. "/socket"
    local listener, why = Net.listen(Net.unix(path))
    if listener == nil then
      local _, _ = sys.rmdir(folder)
      return nil, why
    end
    local channel: Net.Conn? = nil
    local giving = Poll.spawn(function()
      local came = listener:accept(FETCH_NS)
      if came == nil then return end
      channel = came
      -- After a hangup the line can have another connection.
      if line.given or line.conn ~= conn or not give(line, conn, came) then
        local _, _ = came:close()
      end
    end)
    local text = ("%s %s %s\n"):format(path, remote_of(line), local_of(line))
    local open = held(id, line, {
      read = function(at: integer, count: integer): string return text:sub(at + 1, at + count) end,
    })
    local close = open.close
    return { read = open.read, close = function(whole: boolean): (true) | (nil, Failure)
      giving:cancel()
      local came = channel
      if came ~= nil then local _, _ = came:close() end
      local _, _ = listener:close()
      local _, _ = sys.rmdir(folder)
      return close!(whole)
    end }
  end

  --- Returns the folder of connection `id`.
  local function folder(id: string, line: Line): Service.At
    return Service.folder({
      ctl = Service.file({ mode = 0x180, open = function(how: Directory.How): Directory.Open
        return control(id, line, how)
      end }),
      data = Service.file({ mode = 0x180, open = function(_: Directory.How): (Directory.Open) | (nil, Failure)
        return data(id, line)
      end }),
      ["local"] = Service.file({ read = function(): string return local_of(line) .. "\n" end }),
      remote = Service.file({ read = function(): string return remote_of(line) .. "\n" end }),
      socket = Service.file({ mode = 0x100, open = function(_: Directory.How): (Directory.Open) | (nil, Failure)
        return socket(id, line)
      end }),
      status = Service.file({ read = function(): string
        local conn = line.conn
        if conn ~= nil then return if conn:gone() then "Close_wait\n" else "Established\n" end end
        return if line.dialing ~= nil then "Syn_sent\n" else "Closed\n" end
      end }),
    })
  end

  return Service.folder({
    README = Service.readme(README),
    cs = Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      local net, rest = text:match("^%s*(%l+)!(%S+)%s*$")
      if net ~= "tcp" and net ~= "net" then
        return nil, Failure.new("cs takes tcp!HOST!PORT or net!HOST!PORT")
      end
      local host, port = place(rest!)
      if host == nil then return nil, port end
      return answer("/net/tcp/clone " .. host .. "!" .. tostring(port) .. "\n")
    end, nothing),
    dns = Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      local name, kind = text:match("^%s*(%S+)%s+(%S+)%s*$")
      if name == nil or (kind ~= "ip" and kind ~= "ipv6") then
        return nil, Failure.new("dns takes NAME ip or NAME ipv6")
      end
      local found, why = addresses(router, name)
      if found == nil then return nil, why end
      local out: mut {string} = {}
      for _, address in ipairs(found) do
        if (address:find(":", 1, true) ~= nil) == (kind == "ipv6") then
          out[#out + 1] = name .. " " .. kind .. " " .. address .. "\n"
        end
      end
      if #out == 0 then return nil, Failure.new(name .. " has no address of that kind") end
      return answer(table.concat(out))
    end, nothing),
    iproute = Service.file({ read = function(): string return routes(router) end }),
    tcp = Service.folder({
      clone = Service.file({ mode = 0x180, open = function(how: Directory.How): Directory.Open
        local id = tostring(next_id)
        next_id = next_id + 1
        local line: Line = { conn = nil, turn = 0, dialing = nil, holders = 0, asked = "", given = false, sent = nil }
        lines[id] = line
        return control(id, line, how)
      end }),
    }, {
      names = function(): {string}
        local out: mut {string} = {}
        for id in pairs(lines) do
          out[#out + 1] = id
        end
        return out
      end,
      find = function(id: string): Service.At?
        local line = lines[id]
        return if line ~= nil then folder(id, line) else nil end
      end,
    }),
  })
end

return NetSrv
