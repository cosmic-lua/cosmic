--- A tailnet as files, for [`cosmic.directory`]: a program reads the state of a node, follows its changes, and controls it with
--- `cat` and `echo`, and needs no client. A program of `cosmic machine` mounts its service `tailnet`:
---
---     mount /dev/machine/tailnet /net/tailnet
---     cat /net/tailnet/README                     what each file is, and which commands `ctl` takes
---     cat /net/tailnet/status                     the state of this node
---     echo 'up name=desk' > /net/tailnet/ctl      joins the tailnet
---     echo 'serve notes 5640' > /net/tailnet/ctl  offers the service notes of this machine to the others
---
--- [`Files.tree`] makes the files of what controls a node ([`Files.Control`]). [`cosmic.tailnet.member`] is that for a node of the
--- program's own, as `cosmic machine` has it, and [`Files.daemon`] for the tailscaled of this computer:
---
---     Poll.run(function()
---       local net <close> = assert(Directory.serve("/tmp/tailnet", Files.tree(Files.daemon(Tailscale.connect))))
---       assert(Child.run({ "cosmic", "sh", "-c", "cat /tmp/tailnet/status" }, { timeout_ns = Clock.seconds(10) }))
---     end)
---
--- `status` has a [`Files.State`] as JSON, `peers/NAME` a [`Files.Machine`] and `services/NAME` a [`Files.Service`].
--- [`cosmic.tailscale.offers`] does what `serve` in `ctl` asks for.
--- The connections of a tailnet are files of [`cosmic.net.srv`].
--- @public

local Clock = require("cosmic.clock")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Defer = require("cosmic.defer")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local type Offers = require("cosmic.tailscale.offers")
local Service = require("cosmic.service")
local type Tailscale = require("cosmic.tailscale")
local Types = require("cosmic.tailscale.node")

--- The file `README`.
local README <const> = [[
The tailnet of this machine: its state, its machines and services, and the commands to join and leave.

# Files

    status           a JSON object with the state of this node
    login            the address where a person approves this node. Empty if that is not needed
    ctl              takes one command on each line. The write fails with the reason if a command does, and the lines
                     after it are not run. A read gives a line `serve NAME PORT` for each service that is offered
    peers/NAME       a JSON object with what is known of another machine
    services/NAME    a JSON object with a service of the tailnet. There are none if the node is tailscaled, whose status
                     does not name them
    event            a read waits, and gives {"file":"peers/mack","now":{"online":true, ...}} on a line for each other file
                     that has changed since `event` was opened. `now` is what the file has now, or null if it is gone

NAME is the first label of the machine's name, the whole name for a machine of another tailnet, and the ID for one that
has no name in the DNS.

To miss nothing, open `event` first and then read the files. `event` looks for changes twice in a second, and leaves out
what changes and changes back between two looks. While the state cannot be read, a read of `status` fails with the reason,
and `event` gives a line for `status` whose `now` has only `health`, with the reason.

Connections are not files: a program dials a machine by its name, as any other.

# The lines of ctl

    up             joins, and returns once the node runs, `login` has an address, or `state` is `NeedsMachineAuth`, when an
                   admin of the tailnet needs to approve the machine. It takes any of these words:
                     name=NAME        the name that the node asks for
                     authkey=KEY      joins without a person. Without this word, a node that needs to sign in uses the auth
                                      key that factotum has for the server: `cat /mnt/factotum/README` tells how to add
                                      it. If the server refuses that one, `status` says so, and `login` has an address.
                                      `authkey=` with nothing after it uses no key
                     server=URL       another control server
                     serverkey=KEY    the public key of that server. tailscaled refuses it, because it asks the
                                      server itself
                   A node that is in a tailnet needs `logout` before it joins at another server
    down           leaves, and keeps the keys of the node, so the next `up` is the same machine
    logout         leaves, and deletes the keys
    exit NAME      sends what goes to the internet through that machine. `exit` alone no longer does
    serve NAME PORT
                   offers the service NAME that a program of this machine runs to the other machines at that port. NAME can also
                   be the path of a socket, such as /dev/machine/disk.
                   The service gets the login name of each caller as the name of its user. `serve NAME` alone ends the
                   offer. So do `down`, `logout` and the end of the program that serves these files, and an `up` that changes
                   something in a node of the machine itself. If another program
                   moves this computer to another tailnet, end the offer and make it again. With tailscaled, Linux gives
                   only root's programs a port below 1024. A page cannot offer services

# Examples

    echo 'up name=desk' > ctl
    echo 'serve notes 5640' > ctl
    cosmic json -r '$.state' status
    ls peers
    cat peers/mack
]]

--- How long the status that was read last is used again. A listing asks for it once for each name.
local FRESH <const> = Clock.ms(200)
--- The time between two looks for a change, while a program reads `event`.
local LOOKS <const> = Clock.ms(500)
--- The control server of Tailscale.
local CONTROL <const> = "https://controlplane.tailscale.com"

local record Files
  --- What `up` has with it.
  record Up
    --- The name that the node asks for.
    name?: string
    --- A key that joins without a person. "" is for none, and nil for the one that is stored.
    authkey?: string
    --- The address of the control server.
    server?: string
    --- The public key of that server.
    serverkey?: string
  end

  --- The state of the node. Text that is not known is nil, and is not in the JSON.
  record State
    --- The word of tailscaled, such as `Running`, `Stopped` or `NeedsLogin`.
    state: string
    --- The name of the node.
    name?: string
    --- Its addresses.
    addresses: {string}
    --- The name of the tailnet.
    tailnet?: string
    --- What the names of its machines end with.
    suffix?: string
    --- The machine that is chosen to carry what goes to the internet.
    exit?: string
    --- What is wrong.
    health: {string}
  end

  --- Another machine of the tailnet.
  record Machine
    --- Its whole name.
    name: string
    --- Its addresses.
    addresses: {string}
    --- Its operating system.
    system?: string
    --- The login name of its user.
    user?: string
    --- Its tags.
    tags: {string}
    --- Whether it is connected to the control server.
    online: boolean
    --- `offered` if it can carry what goes to the internet, and `used` if it does.
    exit?: string
    --- The address where this node reaches it directly.
    direct?: string
    --- The region of the relay between them, if the way is not direct.
    relay?: string
    --- When it was last online.
    seen?: string
    --- When its key expires.
    expires?: string
  end

  --- A Service of the tailnet.
  record Service
    --- Its name, without the suffix of the tailnet.
    name: string
    --- Its first address.
    address: string
  end

  --- Returns the auth key that is stored for the control server with that address, or false if there is none.
  type Stored = function(server: string): (string | false) | (nil, Failure)

  --- What controls a node.
  interface Control is Types.Source
    --- Joins the tailnet. Returns once the node runs or its status says what a person needs to do. Returns nil and a Failure
    --- if it cannot join, or if the wait is cancelled.
    up: function(Control, how: Up): (true) | (nil, Failure)
    --- Leaves the tailnet, and keeps the keys of the node.
    down: function(Control): (true) | (nil, Failure)
    --- Leaves the tailnet, and deletes the keys of the node.
    logout: function(Control): (true) | (nil, Failure)
    --- Sends what goes to the internet through the machine `name`, or no longer does for "".
    exit: function(Control, name: string): (true) | (nil, Failure)
    --- Returns the machine that [`Files.Control.exit`] chose, or "" if there is none. It is asked while no machine of `now`,
    --- the present status, is the exit node, such as when the chosen one is gone.
    chosen: function(Control, now: Types.Status): (string) | (nil, Failure)
    --- Returns the Services of the tailnet.
    services: function(Control): {Service}
  end
end

--- What the files hold at one moment.
local record View
  status: Files.State
  login: string
  peers: {string: Files.Machine}
  services: {string: Files.Service}
end

--- Returns `text`, or nil if it is empty.
local function known(text: string?): string?
  return if text ~= "" then text else nil end
end

--- Returns the name of `peer` below `peers`.
local function short(peer: Types.Peer, suffix: string): string
  local first, rest = peer.dns_name:match("^([^.]+)%.?(.*)$")
  -- The machine itself chooses its host name, which can be that of another one or have a "/".
  if first == nil then return peer.id end
  return if rest == suffix or rest == "" then first else peer.dns_name end
end

local function about(peer: Types.Peer, users: {integer: Types.User}): Files.Machine
  local user = users[peer.user_id]
  return {
    name = if peer.dns_name ~= "" then peer.dns_name else peer.host_name end,
    addresses = Json.array(peer.addresses),
    system = known(peer.os),
    user = if user ~= nil then known(user.login_name) else nil end,
    tags = Json.array(peer.tags),
    online = peer.online,
    exit = if peer.exit_node then "used" elseif peer.exit_node_option then "offered" else nil end,
    direct = known(peer.direct),
    relay = if peer.direct == "" then known(peer.relay) else nil end,
    seen = known(peer.last_seen),
    expires = known(peer.key_expiry),
  }
end

local function view_of(status: Types.Status, exit: string, services: {Files.Service}): View
  local me = status.self
  local peers: mut {string: Files.Machine} = {}
  for _, peer in ipairs(status.peers) do
    peers[short(peer, status.magic_dns_suffix)] = about(peer, status.users)
  end
  local offered: mut {string: Files.Service} = {}
  for _, service in ipairs(services) do
    offered[service.name] = service
  end
  return {
    status = {
      state = status.backend_state,
      name = if me == nil then nil elseif me.dns_name ~= "" then me.dns_name else known(me.host_name) end,
      addresses = Json.array(status.addresses),
      tailnet = known(status.tailnet),
      suffix = known(status.magic_dns_suffix),
      exit = known(exit),
      health = Json.array(status.health),
    },
    login = status.auth_url or "",
    peers = peers,
    services = offered,
  }
end

--- Returns what each file has, as JSON.
local function files_of(view: View): mut {string: string}
  local out: mut {string: string} = { status = assert(Json.encode_any(view.status)), login = assert(Json.encode(view.login)) }
  for name, object in pairs(view.peers) do
    out["peers/" .. name] = assert(Json.encode_any(object))
  end
  for name, object in pairs(view.services) do
    out["services/" .. name] = assert(Json.encode_any(object))
  end
  return out
end

--- Returns the lines of `event` for what differs between `before` and `now`, in the order of the files.
local function changes(before: {string: string}, now: {string: string}): string
  local names: mut {string} = {}
  for name, text in pairs(now) do
    if before[name] ~= text then names[#names + 1] = name end
  end
  for name in pairs(before) do
    if now[name] == nil then names[#names + 1] = name end
  end
  table.sort(names)
  local out: mut {string} = {}
  for i, name in ipairs(names) do
    out[i] = '{"file":' .. Json.quote(name) .. ',"now":' .. (now[name] or "null") .. "}\n"
  end
  return table.concat(out)
end

--- Returns an object as the text of its file.
local function text_of(object: any): string
  return assert(Json.encode_any(object, { layout = "fractured" })) .. "\n"
end

local function names_in<T>(objects: {string: T}): {string}
  local names: mut {string} = {}
  for name in pairs(objects) do
    names[#names + 1] = name
  end
  return names
end

--- Reads the words of an `up`.
local function up_of(words: string): (Files.Up) | (nil, Failure)
  local taken: mut {string: string} = {}
  for word in words:gmatch("%S+") do
    local name, value = word:match("^(%l+)=(.*)$")
    if value == "" and name ~= "authkey" then
      return nil, Failure.new("up needs a value in each word, such as name=desk")
    end
    if name ~= "name" and name ~= "authkey" and name ~= "server" and name ~= "serverkey" then
      -- A word without "=" can be a key, which nobody else should read.
      return nil, Failure.new("up takes name=, authkey=, server= and serverkey=, not " .. (word:match("^([^=]*)=") or "a word without ="))
    end
    taken[name] = value!
  end
  return { name = taken["name"], authkey = taken["authkey"], server = taken["server"], serverkey = taken["serverkey"] }
end

--- Runs the line `serve` of `ctl`.
local function serve(offers: Offers?, rest: string): (true) | (nil, Failure)
  if offers == nil then return nil, Failure.new("services cannot be offered here") end
  local name, port = rest:match("^(%S+)%s*(%d*)$")
  if name == nil then return nil, Failure.new("use: serve NAME PORT, or serve NAME to end it") end
  if port == "" then
    if not offers:stop(name) then
      return nil, Failure.new(name .. " is not offered: use serve NAME PORT to offer it")
    end
    return true
  end
  local number = math.tointeger(tonumber(port))
  if number == nil then
    return nil, Failure.new("a port is a number from 1 to 65535, not " .. port!)
  end
  return offers:serve(name, number)
end

--- Returns the text of `ctl`.
local function offered(offers: Offers?): string
  local lines: mut {string} = {}
  if offers ~= nil then
    for name, port in pairs(offers:ports()) do
      lines[#lines + 1] = ("serve %s %d\n"):format(name, port)
    end
  end
  table.sort(lines)
  return table.concat(lines)
end

--- Returns what `ctl` takes. `ran` is called after each line, also after one that failed.
local function commands(control: Files.Control, offers: Offers?, ran: function()): {string: Service.Take}
  local leaves = Service.bare(function(verb: string): (true) | (nil, Failure)
    local done, why = nil, nil
    if verb == "down" then done, why = control:down() else done, why = control:logout() end
    if done == nil then return nil, why end
    if offers ~= nil then offers:close() end
    return true
  end)
  local function then_ran(take: Service.Take): Service.Take
    return function(rest: string, verb: string): (true) | (nil, Failure)
      local done, why = take(rest, verb)
      ran()
      if done == nil then return nil, why end
      return true
    end
  end
  return {
    up = then_ran(function(rest: string, _: string): (true) | (nil, Failure)
      local how, why = up_of(rest)
      if how == nil then return nil, why end
      return control:up(how)
    end),
    down = then_ran(leaves),
    logout = then_ran(leaves),
    exit = then_ran(function(rest: string, _: string): (true) | (nil, Failure)
      return control:exit(rest)
    end),
    serve = then_ran(function(rest: string, _: string): (true) | (nil, Failure)
      return serve(offers, rest)
    end),
  }
end

--- Returns the files of the node that `control` controls, for [`Directory.serve`]. `offers` is what `serve` in `ctl` controls, which fails
--- if this is nil. Close it once the files are no longer served.
function Files.tree(control: Files.Control, offers?: Offers): Service.At
  local last: View? = nil
  local read_at = 0
  -- The number of reads and commands so far.
  local turns = 0

  --- Returns the present state, which is at most [`FRESH`] old.
  local function view(): (View) | (nil, Failure)
    local now, recent = Clock.monotonic_ns(), last
    if recent ~= nil and now - read_at < FRESH then return recent end
    turns = turns + 1
    local mine = turns
    local status, why = control:status()
    if status == nil then return nil, why end
    local exit = ""
    for _, peer in ipairs(status.peers) do
      if peer.exit_node then exit = short(peer, status.magic_dns_suffix) end
    end
    if exit == "" then
      local chosen, unknown = control:chosen(status)
      if chosen == nil then return nil, unknown end
      exit = chosen
    end
    local made = view_of(status, exit, control:services())
    -- After a command or a later read, this can be an old state.
    if mine == turns then last, read_at = made, now end
    return made
  end

  --- Returns a file whose text `of` takes from the present state.
  local function shown(of: function(View): string): Service.At
    return Service.file({ read = function(): (string) | (nil, Failure)
      local now, why = view()
      if now == nil then return nil, why end
      return of(now)
    end })
  end

  --- Returns a folder of the objects that `of` takes from the present state.
  local function several<T>(of: function(View): {string: T}): Service.At
    return Service.folder({}, {
      names = function(): ({string}) | (nil, Failure)
        local now, why = view()
        if now == nil then return nil, why end
        return names_in(of(now))
      end,
      find = function(name: string): Service.At?
        local now, why = view()
        if now == nil then error(why.message, 0) end
        local object = of(now)[name]
        return if object ~= nil then Service.file({ read = function(): string return text_of(object) end }) else nil end
      end,
    })
  end

  --- Returns what the files have now, after they had `before`. A state that cannot be read is a trouble in `status`.
  --- Fails only if it is cancelled.
  local function look(before: {string: string}): ({string: string}) | (nil, Failure)
    local now, why = view()
    if now ~= nil then return files_of(now) end
    if why.kind == "cancelled" then return nil, why end
    local files: mut {string: string} = {}
    for name, text in pairs(before) do
      files[name] = text
    end
    files["status"] = assert(Json.encode({ health = Json.array({ why.message }) }))
    return files
  end

  local function follow(how: Directory.How): (Directory.Open) | (nil, Failure)
    if how.writes then return nil, Failure.new("event is only read") end
    local start, unread = look({})
    if start == nil then return nil, unread end
    local before, rest = start, ""
    return { read = function(_: integer, count: integer): (string) | (nil, Failure)
      while rest == "" do
        local slept, why = Clock.sleep(LOOKS)
        if slept == nil then return nil, why end
        local now, ended = look(before)
        if now == nil then return nil, ended end
        rest = changes(before, now)
        before = now
      end
      local given = rest:sub(1, count)
      rest = rest:sub(count + 1)
      return given
    end }
  end

  return Service.folder({
    README = Service.readme(README),
    event = Service.file({ open = follow }),
    ctl = Service.control(function(): string return offered(offers) end, commands(control, offers, function()
      last, turns = nil, turns + 1
    end)),
    login = shown(function(now: View): string
      return if now.login ~= "" then now.login .. "\n" else "" end
    end),
    peers = several(function(now: View): {string: Files.Machine} return now.peers end),
    services = several(function(now: View): {string: Files.Service} return now.services end),
    status = shown(function(now: View): string return text_of(now.status) end),
  })
end

--- Returns the address of a control server as one text. "" is Tailscale's own, which has two names.
local function server_of(address: string): string
  local server = address:gsub("/+$", "")
  return if server == "" or server == "https://login.tailscale.com" then CONTROL else server end
end

--- The tailscaled of this computer. It is looked for at each call, as it can start and end while the files are there.
local class Daemon is Files.Control
  connect: function(): (Tailscale.Client) | (nil, Failure)
  stored: Files.Stored
  --- How long the stored key may take to sign in.
  wait_ns: integer
  --- Why the last `up` could not use the stored auth key, or "".
  mut unused: string

  function status(self): (Types.Status) | (nil, Failure)
    local ts, why = self.connect()
    if ts == nil then return nil, why end
    local now, unread = ts:status()
    if now == nil then return nil, unread end
    if now.backend_state == "Running" then self.unused = "" end
    if self.unused == "" then return now end
    return { ...now, health = { self.unused, table.unpack(now.health) } }
  end

  --- Has tailscaled sign in with `key`, or ask a person for "". It starts with `prefs`, if given.
  function signs_in(self, key: string, prefs?: {string: Json.Value}): (true) | (nil, Failure)
    local how: mut {string: Json.Value} = { AuthKey = key }
    if prefs ~= nil then how["UpdatePrefs"] = prefs end
    local done, undone = self:send("POST", "start", how)
    if done == nil then return nil, undone end
    return self:send("POST", "login-interactive")
  end

  --- Has tailscaled sign in with the auth key `key` at `server`, whatever server another program chooses meanwhile.
  function joins(self, ts: Tailscale.Client, key: string, server: string, name?: string): (true) | (nil, Failure)
    local reply, unsent = ts:request("GET", "/localapi/v0/prefs")
    if reply == nil then return nil, unsent end
    if reply.status ~= 200 then
      return nil, Failure.new(("tailscaled refused (%d) to give its settings"):format(reply.status))
    end
    local now, unread = Json.decode_object(reply.body)
    if now == nil then return nil, Failure.within(unread, "the settings of tailscaled") end
    local all: mut {string: Json.Value} = {}
    for setting, value in pairs(now) do
      all[setting] = value
    end
    all["WantRunning"], all["ControlURL"] = true, server
    if name ~= nil then all["Hostname"] = name end
    return self:signs_in(key, all)
  end

  --- Sends one change.
  function send(self, method: string, path: string, body?: {string: Json.Value}): (true) | (nil, Failure)
    local ts, why = self.connect()
    if ts == nil then return nil, why end
    local reply, unsent = ts:request(method, "/localapi/v0/" .. path, if body ~= nil then assert(Json.encode(body)) else nil end)
    if reply == nil then return nil, unsent end
    if reply.status < 200 or reply.status > 299 then
      -- Some endpoints refuse with `{"Error": "..."}`, others with text.
      local decoded, _ = Json.decode_object(reply.body)
      local said = if decoded ~= nil then Json.string_of(decoded["Error"]) else nil end
      return nil, Failure.new(("tailscaled refused (%d): %s"):format(reply.status, ((said or reply.body):gsub("%s+$", ""))))
    end
    return true
  end

  function up(self, how: Files.Up): (true) | (nil, Failure)
    if how.serverkey ~= nil then
      return nil, Failure.new("tailscaled asks the server for its key itself: leave out serverkey=")
    end
    local ts, why = self.connect()
    if ts == nil then return nil, why end
    local before, unread = ts:status()
    if before == nil then return nil, unread end
    local prefs, unknown = ts:prefs()
    if prefs == nil then return nil, unknown end
    local signs_in = before.self == nil or before.backend_state == "NeedsLogin" or before.backend_state == "NoState"
    if not signs_in and how.server ~= nil and server_of(how.server) ~= server_of(prefs.control_url) then
      -- The keys of this node are good only at its own server.
      return nil, Failure.new("this computer is a machine of " .. server_of(prefs.control_url) .. ": `logout` first")
    end
    -- It tells of an error that comes from now on.
    local heard, unheard = ts:watch({ initial_state = false })
    if heard == nil then return nil, unheard end
    local events <close> = heard
    local wanted: mut {string: Json.Value} = { WantRunning = true, WantRunningSet = true }
    if how.name ~= nil then wanted["Hostname"], wanted["HostnameSet"] = how.name, true end
    if how.server ~= nil then wanted["ControlURL"], wanted["ControlURLSet"] = how.server, true end
    local done, unset = self:send("PATCH", "prefs", wanted)
    if done == nil then return nil, unset end
    self.unused = ""
    -- The stored key, until it turns out that it does not work.
    local stored: string? = nil
    -- Whether an error can still be about that key: tailscaled can have sent one before it started without the key.
    local stray = false
    local function asks_person(key: string, trouble: string): (true) | (nil, Failure)
      -- A server could repeat the key, and each program can read the status.
      self.unused = "the stored auth key is not used: " .. table.concat(String.split(trouble, key), "KEY")
      stored, stray = nil, true
      return self:signs_in("")
    end
    local limit: Poll.Task? = nil
    local _ <close> = Defer.new(function()
      local timer = limit
      if timer ~= nil then timer:kill() end
    end)
    if signs_in then
      local server = server_of(how.server or prefs.control_url)
      local kept: string | false = false
      if how.authkey == nil then
        local read, lost = self.stored(server)
        if read == nil then
          self.unused = "the stored auth key cannot be read: " .. lost.message
        else
          kept = read
        end
      end
      -- It asks another server only once it starts again.
      if kept is string then
        stored = kept
        done, unset = self:joins(ts, kept, server, how.name)
        -- It tells of no error if the server refuses a key by an HTTP status, as Headscale does.
        limit = Poll.spawn(function()
          local slept, _ = Clock.sleep(self.wait_ns)
          if slept == nil then return end
          local now = ts:status()
          local waits = now == nil or (now.auth_url == nil and (now.backend_state == "NeedsLogin" or now.backend_state == "NoState"))
          if waits and stored ~= nil then
            local _, _ = asks_person(kept, "the server did not take it in time")
          end
        end)
      else
        done, unset = self:signs_in(how.authkey or "")
      end
      if done == nil then return nil, unset end
    end
    while true do
      local now, lost = ts:status()
      if now == nil then return nil, lost end
      if now.backend_state == "Running" or now.backend_state == "NeedsMachineAuth" or now.auth_url ~= nil then
        return true
      end
      prefs, unknown = ts:prefs()
      if prefs == nil then return nil, unknown end
      if not prefs.want_running then return nil, Failure.new("another command ended this join") end
      local event, ended = events:next()
      if event == nil then return nil, ended end
      if event == false then return nil, Failure.new("tailscaled ended") end
      -- The server took the key. The state stays `NeedsLogin` until the server also tells of the tailnet.
      if event.login_finished then stored = nil end
      if event.error ~= nil then
        if stored ~= nil then
          done, unset = asks_person(stored!, event.error)
          if done == nil then return nil, unset end
        elseif stray then
          stray = false
        else
          return nil, Failure.new("tailscaled: " .. event.error)
        end
      end
    end
  end

  function down(self): (true) | (nil, Failure)
    return self:send("PATCH", "prefs", { WantRunning = false, WantRunningSet = true })
  end

  function logout(self): (true) | (nil, Failure)
    self.unused = ""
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

  function chosen(self, now: Types.Status): (string) | (nil, Failure)
    local ts, why = self.connect()
    if ts == nil then return nil, why end
    local prefs, unread = ts:prefs()
    if prefs == nil then return nil, unread end
    for _, peer in ipairs(now.peers) do
      if peer.id == prefs.exit_node_id then return short(peer, now.magic_dns_suffix) end
    end
    return prefs.exit_node_id
  end

  function services(self): {Files.Service}
    return {}
  end
end

--- Returns the control of the tailscaled that `connect` finds, such as [`Tailscale.connect`]. The user of this program needs
--- to be its operator to change something, as for the command `tailscale`. `up` takes an auth key from `stored`, if given.
--- If that does not sign in within `wait_ns` (30 seconds if nil), a person signs in.
function Files.daemon(connect: function(): (Tailscale.Client) | (nil, Failure), stored?: Files.Stored, wait_ns?: integer): Files.Control
  local daemon: Daemon = { connect = connect, unused = "", wait_ns = wait_ns or Clock.seconds(30), stored = stored or function(_: string): false
    return false
  end }
  return daemon
end

return Files
