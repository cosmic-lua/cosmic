--- A tailnet as files, for [`cosmic.directory`]: a program reads the state of a node, follows its changes, and controls it with
--- `cat` and `echo`, and needs no client. `cosmic machine` serves one at `/net/tailnet` for its programs.
---
---     cat /net/tailnet/status                     the state of this node, a name and a value in each line
---     cat /net/tailnet/login                      where a person approves this node; empty where that is not needed
---     echo 'up name=desk' > /net/tailnet/ctl      joins the tailnet
---     ls /net/tailnet/peers                       the other machines
---     cat /net/tailnet/peers/mack                 what is known of one
---     cat /net/tailnet/log                        each change, as it happens
---
--- [`Files.tree`] makes the files of what controls a node ([`Files.Control`]), and [`Files.daemon`] is that for the tailscaled
--- of this computer:
---
---     Poll.run(function()
---       local net <close> = assert(Directory.serve("/tmp/tailnet", Files.tree(Files.daemon(Tailscale.connect))))
---       assert(Child.run({ "cosmic", "sh", "-c", "cat /tmp/tailnet/status" }, { timeout_ns = Clock.seconds(10) }))
---     end)
---
--- **status** has these names, each only if there is a value: `state` (the word of tailscaled, such as `Running`,
--- `Stopped` or `NeedsLogin`), `name`, `address` (one line for each), `tailnet`, `suffix` (of the names of all machines),
--- `exit` (the machine that carries what goes to the internet) and `health` (one line for each trouble).
---
--- **peers/NAME** has `name`, `address`, `system`, `user`, `tag`, `online` (`yes` or `no`), `exit` (`offered` or `used`),
--- `path` (`direct` and an address, or `relay` and a region), `seen` and `expires`. NAME is the first label of the machine's
--- name, and the whole name for a machine of another tailnet. **services/NAME** has the `name` and `address` of a Service.
--- There are none for tailscaled, whose status does not name them.
---
--- **ctl** takes one command in each line. A write fails with the reason if a command does, and the lines after it are not run.
---
--- - `up` joins, and returns once the node runs or `login` has an address. It can have `name=NAME`, `authkey=KEY` (joins
---   without a person), `server=URL` and `serverkey=KEY` (another control server, and its public key).
--- - `down` leaves, and keeps the keys of the node, so the next `up` is the same machine.
--- - `logout` leaves, and deletes the keys.
--- - `exit NAME` sends what goes to the internet through that machine, and `exit` alone no longer does.
---
--- **log** has a line for each line that comes in or goes from the other files after it was opened, with `+` or `-` and the file in
--- front: `+ peers/mack online yes`. So open it first and then read the files, to miss nothing.
---
--- Connections are not files: a program dials a machine by its name, as any other.
--- @public

local Clock = require("cosmic.clock")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local type Tailscale = require("cosmic.tailscale")
local Types = require("cosmic.tailscale.node")

--- How long the status that was read last is used again. A listing asks for it once for each name.
local FRESH <const> = Clock.ms(200)
--- The time between two looks for a change, while a program reads the log.
local LOOKS <const> = Clock.ms(500)
--- How long `up` waits for the node to run or for an address.
local JOINS <const> = Clock.seconds(20)

local record Files
  --- What `up` has with it.
  record Up
    --- The name that the node asks for.
    name?: string
    --- A key that joins without a person.
    authkey?: string
    --- The address of the control server.
    server?: string
    --- The public key of that server.
    serverkey?: string
  end

  --- A Service of the tailnet.
  record Service
    --- Its name in the tailnet, without the suffix.
    name: string
    --- Its first address.
    address: string
  end

  --- What controls a node.
  interface Control is Types.Source
    --- Joins the tailnet. Returns once the node runs or its status has an address for a person, or nil and a Failure if
    --- neither came.
    up: function(Control, how: Up): (true) | (nil, Failure)
    --- Leaves the tailnet, and keeps the keys of the node.
    down: function(Control): (true) | (nil, Failure)
    --- Leaves the tailnet, and deletes the keys of the node.
    logout: function(Control): (true) | (nil, Failure)
    --- Sends what goes to the internet through the machine `name`, or no longer does for "".
    exit: function(Control, name: string): (true) | (nil, Failure)
    --- Returns the Services of the tailnet.
    services: function(Control): {Service}
  end
end

--- Text of lines that each have a name and a value.
local class Lines
  mut text: string

  --- Adds a line. Leaves out an empty value.
  function add(self, name: string, value: string?)
    if value == nil or value == "" then return end
    -- A machine chooses some of these values itself, and each is one line.
    self.text = self.text .. name .. " " .. value:gsub("%c", " ") .. "\n"
  end
end

--- What the files hold at one moment.
local record View
  status: string
  login: string
  peers: {string: string}
  services: {string: string}
end

--- Returns the name of `peer` below `peers`.
local function short(peer: Types.Peer, suffix: string): string
  local first, rest = peer.dns_name:match("^([^.]+)%.?(.*)$")
  if first == nil then return if peer.host_name ~= "" then peer.host_name else peer.id end end
  return if rest == suffix or rest == "" then first else peer.dns_name end
end

local function text_of_peer(peer: Types.Peer, users: {integer: Types.User}): string
  local lines: Lines = { text = "" }
  local user = users[peer.user_id]
  lines:add("name", if peer.dns_name ~= "" then peer.dns_name else peer.host_name end)
  for _, address in ipairs(peer.addresses) do
    lines:add("address", address)
  end
  lines:add("system", peer.os)
  lines:add("user", if user ~= nil then user.login_name else nil end)
  for _, tag in ipairs(peer.tags) do
    lines:add("tag", tag)
  end
  lines:add("online", if peer.online then "yes" else "no" end)
  lines:add("exit", if peer.exit_node then "used" elseif peer.exit_node_option then "offered" else nil end)
  lines:add("path", if peer.direct ~= "" then "direct " .. peer.direct elseif peer.relay ~= "" then "relay " .. peer.relay else nil end)
  lines:add("seen", peer.last_seen)
  lines:add("expires", peer.key_expiry)
  return lines.text
end

local function view_of(status: Types.Status, services: {Files.Service}): View
  local lines: Lines = { text = "" }
  local me = status.self
  lines:add("state", status.backend_state)
  lines:add("name", if me == nil then nil elseif me.dns_name ~= "" then me.dns_name else me.host_name end)
  for _, address in ipairs(status.addresses) do
    lines:add("address", address)
  end
  lines:add("tailnet", status.tailnet)
  lines:add("suffix", status.magic_dns_suffix)
  local peers: mut {string: string} = {}
  for _, peer in ipairs(status.peers) do
    local name = short(peer, status.magic_dns_suffix)
    if peer.exit_node then lines:add("exit", name) end
    peers[name] = text_of_peer(peer, status.users)
  end
  for _, trouble in ipairs(status.health) do
    lines:add("health", trouble)
  end
  local offered: mut {string: string} = {}
  for _, service in ipairs(services) do
    local its: Lines = { text = "" }
    its:add("name", service.name)
    its:add("address", service.address)
    offered[service.name] = its.text
  end
  local login: Lines = { text = "" }
  login:add("login", status.auth_url)
  return { status = lines.text, login = login.text:sub(#"login " + 1), peers = peers, services = offered }
end

--- Returns the lines of all files, each with the file in front.
local function lines_of(view: View): {string: boolean}
  local out: mut {string: boolean} = {}
  local function put(file: string, text: string)
    for line in text:gmatch("[^\n]+") do
      out[file .. " " .. line] = true
    end
  end
  put("status", view.status)
  put("login", view.login)
  for name, text in pairs(view.peers) do
    put("peers/" .. name, text)
  end
  for name, text in pairs(view.services) do
    put("services/" .. name, text)
  end
  return out
end

--- Returns what `now` has and `before` has not, one line for each with `mark` in front, in order.
local function only_in(now: {string: boolean}, before: {string: boolean}, mark: string): string
  local out: mut {string} = {}
  for line in pairs(now) do
    if before[line] ~= true then out[#out + 1] = mark .. " " .. line .. "\n" end
  end
  table.sort(out)
  return table.concat(out)
end

local function names_in(texts: {string: string}): {string}
  local names: mut {string} = {}
  for name in pairs(texts) do
    names[#names + 1] = name
  end
  return names
end

--- Reads the words of an `up`.
local function up_of(words: string): (Files.Up) | (nil, Failure)
  local taken: mut {string: string} = {}
  for word in words:gmatch("%S+") do
    local name, value = word:match("^(%l+)=(.+)$")
    if name ~= "name" and name ~= "authkey" and name ~= "server" and name ~= "serverkey" then
      return nil, Failure.new("up takes name=, authkey=, server= and serverkey=, not " .. word:match("^[^=]*")!)
    end
    taken[name] = value!
  end
  return { name = taken["name"], authkey = taken["authkey"], server = taken["server"], serverkey = taken["serverkey"] }
end

--- Runs one line of `ctl`.
local function command(control: Files.Control, line: string): (true) | (nil, Failure)
  local verb, rest = line:match("^%s*(%S+)%s*(.-)%s*$")
  if verb == nil or rest == nil then return true end
  if verb == "up" then
    local how, why = up_of(rest)
    if how == nil then return nil, why end
    return control:up(how)
  elseif verb == "exit" then
    return control:exit(rest)
  elseif rest == "" and verb == "down" then
    return control:down()
  elseif rest == "" and verb == "logout" then
    return control:logout()
  end
  return nil, Failure.new("ctl takes up, down, logout and exit NAME, not " .. line)
end

--- Returns the files of the node that `control` controls, for [`Directory.serve`].
function Files.tree(control: Files.Control): function(path: string): Directory.File?
  local last: View? = nil
  local read_at = 0

  --- Returns the present state, which is at most [`FRESH`] old.
  local function view(): (View) | (nil, Failure)
    local now, known = Clock.monotonic_ns(), last
    if known ~= nil and now - read_at < FRESH then return known end
    local status, why = control:status()
    if status == nil then return nil, why end
    local made = view_of(status, control:services())
    last, read_at = made, now
    return made
  end

  --- Returns a file whose text `of` takes from the present state.
  local function shown(of: function(View): string): Directory.File
    return { read = function(): (string) | (nil, Failure)
      local now, why = view()
      if now == nil then return nil, why end
      return of(now)
    end }
  end

  --- Returns the directory of `of`, or one file of it.
  local function several(name: string, of: function(View): {string: string}): Directory.File?
    if name == "" then
      return { names = function(): ({string}) | (nil, Failure)
        local now, why = view()
        if now == nil then return nil, why end
        return names_in(of(now))
      end }
    end
    local now, why = view()
    if now == nil then error(why.message, 0) end
    local text = of(now)[name]
    if text == nil then return nil end
    return { read = function(): string return text end }
  end

  --- Returns the lines of all files now. A state that cannot be read is a trouble in it.
  local function lines(): {string: boolean}
    local now, why = view()
    if now == nil then return { ["status health " .. why.message:gsub("%c", " ")] = true } end
    return lines_of(now)
  end

  local function follow(how: Directory.How): (Directory.Open) | (nil, Failure)
    if how.writes then return nil, Failure.new("the log is only read") end
    local before, rest = lines(), ""
    return { read = function(_: integer, count: integer): (string) | (nil, Failure)
      while rest == "" do
        local slept, why = Clock.sleep(LOOKS)
        if slept == nil then return nil, why end
        local now = lines()
        rest = only_in(before, now, "-") .. only_in(now, before, "+")
        before = now
      end
      local given = rest:sub(1, count)
      rest = rest:sub(count + 1)
      return given
    end }
  end

  local function write(data: string): (true) | (nil, Failure)
    for line in data:gmatch("[^\n]+") do
      local done, why = command(control, line)
      last = nil
      if done == nil then return nil, why end
    end
    return true
  end

  return function(path: string): Directory.File?
    if path == "" then
      return { names = function(): {string}
        return { "ctl", "log", "login", "peers", "services", "status" }
      end }
    elseif path == "ctl" then
      return { write = write }
    elseif path == "log" then
      return { open = follow }
    elseif path == "login" then
      return shown(function(now: View): string return now.login end)
    elseif path == "status" then
      return shown(function(now: View): string return now.status end)
    end
    local directory, name = path:match("^(%l+)/?([^/]*)$")
    if directory == "peers" then
      return several(name or "", function(now: View): {string: string} return now.peers end)
    elseif directory == "services" then
      return several(name or "", function(now: View): {string: string} return now.services end)
    end
    return nil
  end
end

--- The tailscaled of this computer. It is looked for at each call, as it can start and end while the files are there.
local class Daemon is Files.Control
  connect: function(): (Tailscale.Client) | (nil, Failure)

  function status(self): (Types.Status) | (nil, Failure)
    local ts, why = self.connect()
    if ts == nil then return nil, why end
    return ts:status()
  end

  --- Sends one change.
  function send(self, method: string, path: string, body?: {string: Json.Value}): (true) | (nil, Failure)
    local ts, why = self.connect()
    if ts == nil then return nil, why end
    local reply, unsent = ts:request(method, "/localapi/v0/" .. path, if body ~= nil then assert(Json.encode(body)) else nil end)
    if reply == nil then return nil, unsent end
    if reply.status < 200 or reply.status > 299 then
      return nil, Failure.new(("tailscaled refused (%d): %s"):format(reply.status, (reply.body:gsub("%s+$", ""))))
    end
    return true
  end

  function up(self, how: Files.Up): (true) | (nil, Failure)
    if how.serverkey ~= nil then
      return nil, Failure.new("tailscaled asks the server for its key itself: leave out serverkey=")
    end
    local before, unread = self:status()
    if before == nil then return nil, unread end
    local wanted: mut {string: Json.Value} = { WantRunning = true, WantRunningSet = true }
    if how.name ~= nil then wanted["Hostname"], wanted["HostnameSet"] = how.name, true end
    if how.server ~= nil then wanted["ControlURL"], wanted["ControlURLSet"] = how.server, true end
    local done, why = self:send("PATCH", "prefs", wanted)
    if done == nil then return nil, why end
    if before.self == nil or before.backend_state == "NeedsLogin" or before.backend_state == "NoState" then
      -- It asks another server only once it starts again.
      done, why = self:send("POST", "start", { AuthKey = how.authkey or "" })
      if done == nil then return nil, why end
      done, why = self:send("POST", "login-interactive")
      if done == nil then return nil, why end
    end
    local deadline = Clock.monotonic_ns() + JOINS
    while true do
      local now, lost = self:status()
      if now == nil then return nil, lost end
      if now.backend_state == "Running" or now.backend_state == "NeedsMachineAuth" or now.auth_url ~= nil then
        return true
      end
      if Clock.monotonic_ns() > deadline then
        return nil, Failure.new("the node did not join in time: " .. (now.health[1] or ("it is " .. now.backend_state)))
      end
      local slept, cancelled = Clock.sleep(Clock.ms(100))
      if slept == nil then return nil, cancelled end
    end
  end

  function down(self): (true) | (nil, Failure)
    return self:send("PATCH", "prefs", { WantRunning = false, WantRunningSet = true })
  end

  function logout(self): (true) | (nil, Failure)
    return self:send("POST", "logout")
  end

  function exit(self, name: string): (true) | (nil, Failure)
    local id = ""
    if name ~= "" then
      local now, why = self:status()
      if now == nil then return nil, why end
      for _, peer in ipairs(now.peers) do
        local named = peer.dns_name == name or short(peer, now.magic_dns_suffix) == name
        for _, address in ipairs(peer.addresses) do
          if address == name then named = true end
        end
        if named then
          if not peer.exit_node_option then
            return nil, Failure.new(name .. " does not offer to be an exit node")
          end
          id = peer.id
        end
      end
      if id == "" then return nil, Failure.new("no machine of the tailnet is named " .. name) end
    end
    return self:send("PATCH", "prefs", { ExitNodeID = id, ExitNodeIDSet = true, ExitNodeIP = "", ExitNodeIPSet = true })
  end

  function services(self): {Files.Service}
    return {}
  end
end

--- Returns the control of the tailscaled that `connect` finds, such as [`Tailscale.connect`]. The user of this program needs
--- to be its operator to change something, as for the command `tailscale`.
function Files.daemon(connect: function(): (Tailscale.Client) | (nil, Failure)): Files.Control
  local daemon: Daemon = { connect = connect }
  return daemon
end

return Files
