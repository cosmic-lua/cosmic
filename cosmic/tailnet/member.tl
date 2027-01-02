--- This machine as a member of a tailnet, by a node of its own ([`cosmic.tailnet`]): it needs no tailscaled. The member joins and
--- leaves as the files of [`cosmic.tailscale.srv`] tell it, stores its choices and its keys, and joins again by itself at the next
--- start. `cosmic machine` has one. It is the same on each host:
---
---     Poll.run(function()
---       local member <close> = Member.new({ state = state })
---       member:start()
---       -- The files `status`, `ctl` and the others.
---       local files <close> = assert(Directory.serve("/net/tailnet", Files.tree(member)))
---       -- The network as files. What is not in the tailnet goes by the network of this program.
---       local net <close> = assert(Directory.serve("/net.alt", NetSrv.tree(member:router())))
---       assert(Child.run({ "cosmic", "sh" }, { timeout_ns = Child.FOREVER }))
---     end)
---
--- [`Member.Membership`] is a [`Files.Control`], and three more of its methods connect it to other parts of a program:
---
--- - [`Member.Membership.router`] is the tailnet for connections that programs make. It is the same one before, during and after a
---   membership, because each connection asks what is true then.
--- - [`Member.Membership.offers`] is the tailnet for [`cosmic.tailscale.offers`].
--- - [`Member.Membership.close`] ends the node, and keeps the membership for the next start.
---
--- **The state** is one text, which has the private keys of the node. The program that makes the member says where it is stored
--- ([`Member.State`]).
--- @public

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local type Files = require("cosmic.tailscale.srv")
local HostName = require("cosmic.net.host_name")
local Ip = require("cosmic.net.ip")
local Json = require("cosmic.json")
local type Key = require("cosmic.key")
local type Net = require("cosmic.net")
local type Offers = require("cosmic.tailscale.offers")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.net.proxy")
local Router = require("cosmic.net.router")
local String = require("cosmic.string")
local TailKey = require("cosmic.tailnet.key")
local Tailnet = require("cosmic.tailnet")
local type Tailscale = require("cosmic.tailscale")
local type TsNode = require("cosmic.tailscale.node")

local CONTROL <const> = "https://controlplane.tailscale.com"
--- The longest time that a connection waits for a join that began just before it.
local WAIT_NS <const> = Clock.seconds(20)
--- The time between two tries to join, at first and at most.
local RETRY_NS <const>, RETRY_MOST_NS <const> = Clock.seconds(1), Clock.seconds(60)
--- What the names of the choices begin with in the state, to keep them apart from those of [`cosmic.tailnet`].
local CHOSEN <const> = "chosen."
local AWAY <const> = "this machine is not on a tailnet: `up` first"

local ELSEWHERE <const> = "another program with the same keys is on the tailnet now. A `cosmic machine` with a --name has keys of its own"

--- Returns `text` without the auth key `key`, which control can repeat.
local function hidden(text: string, key?: string): string
  return if key ~= nil and key ~= "" then table.concat(String.split(text, key), "KEY") else text end
end

local record Shapes
  --- Where the state of a member is stored.
  interface State
    --- Returns the text that was stored last, or false if there is none.
    read: function(State): (string | false) | (nil, Failure)
    --- Stores `text` in place of the last one. Returns once it is safe.
    write: function(State, text: string): (true) | (nil, Failure)
    --- Takes the state for this program alone, because two nodes with the same keys disturb each other. Returns false if
    --- another program has it. Does not wait for that one.
    take: function(State): (boolean) | (nil, Failure)
    --- Lets other programs take the state.
    release: function(State)
  end

  --- Options for [`Member.new`].
  record Options
    --- Where the state is stored.
    state: State
    --- Returns the auth key that is stored for a control server. The node uses it if it must sign in.
    stored?: Files.Stored
    --- The name that the node asks for until `up name=` gives one. Defaults to "cosmic".
    name?: string
    --- Takes each line that the node logs. Defaults to none.
    log?: function(line: string)
    --- Returns the options to make a node with, from those that the member chose. A test replaces the network here.
    adapt?: function(Tailnet.Options): Tailnet.Options
  end
end

--- One try to be in the tailnet, from `up` until the member leaves or another `up` comes.
local class Join
  --- Whether it has ended. Control can still answer its node then, which must change nothing any more.
  mut over: boolean
  --- Whether the node has joined.
  mut joined: boolean
  --- When a connection stops to wait for it, on the monotonic clock.
  patience: integer
  --- The node of the last try.
  mut node?: Tailnet.Node
  --- What joins, until the node has joined.
  mut task?: Poll.Task
  --- Whether another program has the state, and is the node.
  mut elsewhere: boolean
  --- Where a person approves the node, or "".
  mut login: string
  --- Whether an admin of the tailnet has to approve the node.
  mut unapproved: boolean
  --- Why the last try failed, or "".
  mut trouble: string
  --- Why the stored auth key did not work, or "".
  mut unkeyed: string
end

--- The tailnet of a member as a network that is always there. Each question goes to the one that the member is in at that time.
local class Present is Router.Network
  --- Returns the network of this moment, or nil while there is none.
  now: function(): Router.Network?
  --- Waits while the node joins, if that began just now.
  joins: function()

  --- Returns the network that is there now. Waits for the join if the network takes `host` and the node is not there yet.
  function for_host(self, host: string): Router.Network?
    local network = self.now()
    if network ~= nil and (network:claims(host) or (network:carries_rest() and not HostName.is_local(host))) then
      self.joins()
      network = self.now()
    end
    return network
  end

  function claims(self, host: string): boolean
    local network = self.now()
    return network ~= nil and network:claims(host)
  end

  function lookup(self, host: string): string?
    local network = self:for_host(host)
    return if network ~= nil then network:lookup(host) else nil end
  end

  function carries_rest(self): boolean
    local network = self.now()
    return network ~= nil and network:carries_rest()
  end

  function ranges(self): {string}
    local network = self.now()
    return if network ~= nil then network:ranges() else {} end
  end

  function dial(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    -- An address has no lookup that would have waited.
    local network = if Ip.address(host) ~= nil then self:for_host(host) else self.now() end
    -- The machine has just left.
    if network == nil then return nil, Proxy.outside(host) end
    return network:dial(host, port, timeout_ns)
  end
end

local LEFT <const>: Failure = Failure.new("this machine left the tailnet")

--- The state as the node of one join uses it. After that join it refuses, because a late answer of control may not bring back keys that
--- `logout` deleted.
local class Lent is Tailnet.State
  join: Join
  values: function(): mut {string: string}
  store: function(): (true) | (nil, Failure)

  function read(self, name: string): (string | false) | (nil, Failure)
    if self.join.over then return nil, LEFT end
    local value = self.values()[name]
    if value == nil then return false end
    return value
  end

  function write(self, name: string, value: string): (true) | (nil, Failure)
    if self.join.over then return nil, LEFT end
    self.values()[name] = value
    return self.store()
  end
end

--- This machine as a member of a tailnet.
local class Membership is Files.Control
  --- What it was made with.
  how: Shapes.Options
  --- The state, by name.
  mut values: mut {string: string}
  --- Whether this program has taken the state.
  mut held: boolean
  --- The join, from `up` until the machine leaves.
  mut now?: Join
  --- Wakes what waits for a change of the join.
  changed: Poll.Waiters
  --- Held by what takes, changes or releases the state, so one command ends before the next one.
  turn: Poll.Lock
  --- Held by each write, so the last one has the last values.
  writes: Poll.Lock

  --- Reads the state.
  function load(self): (true) | (nil, Failure)
    local text, unread = self.how.state:read()
    if text == nil then return nil, Failure.within(unread, "the state of the tailnet") end
    local values: mut {string: string} = {}
    if text ~= false then
      local object, bad = Json.decode_object(text)
      if object == nil then return nil, Failure.within(bad, "the state of the tailnet") end
      for name, value in pairs(object) do
        if value is string then values[name] = value end
      end
      -- TODO: Remove this in February 2027. The node of use.cosmic.as and its apps kept the choices by this name before their machine was the node.
      for name, value in pairs(object) do
        local choice = name:match("^page%.(.+)$")
        if choice ~= nil and value is string then
          values[name] = nil
          -- This node never writes that name, so the older one wrote last.
          values[CHOSEN .. choice] = value
        end
      end
    end
    self.values = values
    return true
  end

  --- Stores the state.
  function store(self): (true) | (nil, Failure)
    local own, ended = self.writes:acquire()
    if own == nil then return nil, ended end
    local _ <close> = Defer.new(function() self.writes:release() end)
    local out: mut {string: Json.Value} = {}
    for name, value in pairs(self.values) do
      out[name] = value
    end
    local stored, why = self.how.state:write(assert(Json.encode(out)))
    if stored == nil then
      return nil, Failure.within(why, "the state of the tailnet is not stored")
    end
    return true
  end

  --- Takes the state for this program, and reads what other programs made of it before. Returns false if another program has it.
  function take(self): (boolean) | (nil, Failure)
    if self.held then return true end
    local taken, why = self.how.state:take()
    if taken == nil then return nil, why end
    if not taken then return false end
    self.held = true
    local loaded, unread = self:load()
    if loaded == nil then
      self:release()
      return nil, unread
    end
    return true
  end

  --- Lets other programs have the state.
  function release(self)
    if not self.held then return end
    self.held = false
    self.how.state:release()
  end

  --- Returns the choice `name`, or "".
  function choice(self, name: string): string
    return self.values[CHOSEN .. name] or ""
  end

  --- Changes the choices, and leaves it to [`store`] to keep them.
  function choose(self, choices: {string: string})
    for name, value in pairs(choices) do
      self.values[CHOSEN .. name] = value
    end
  end

  --- Ends the join that is there, and its node.
  function stop(self)
    local was = self.now
    if was == nil then return end
    self.now = nil
    was.over = true
    if was.node ~= nil then was.node!:close() end
    -- The node closes no connection on which it still waits for the approval of a person.
    if was.task ~= nil then was.task!:cancel() end
    self.changed:wake()
  end

  --- Returns a node with the choices, for `join`. `auth_key` is as in [`Files.Up`].
  function made(self, join: Join, auth_key?: string): (Tailnet.Node) | (nil, Failure)
    local control, key_text = self:choice("control"), self:choice("control_key")
    local public: Key.Public? = nil
    if key_text ~= "" then
      local read, why = TailKey.parse_public("machine", key_text)
      if read == nil then return nil, why end
      public = read
    end
    local state: Lent = { join = join, values = function(): mut {string: string}
      return self.values
    end,
      store = function(): (true) | (nil, Failure) return self:store() end }
    -- The choice stays with that machine. Another one could take its name.
    local exit = self:choice("exit_address")
    local options: Tailnet.Options = {
      hostname = self:name(),
      state = state,
      control_url = control,
      control_key = public,
      auth_key = auth_key,
      stored_key = if auth_key == nil then self.how.stored else nil end,
      derp_http = control:find("^http://") ~= nil,
      exit_node = if exit ~= "" then exit else nil end,
      log = function(line: string)
        -- The end of the node cuts its connections, which is no trouble to tell.
        if join.over then return end
        if self.how.log ~= nil then self.how.log!(hidden(line, auth_key)) end
        if line:find("^the stored auth key ") ~= nil then join.unkeyed = line end
      end,
      on_login_url = function(url: string)
        join.login = url
        self.changed:wake()
      end,
      on_unapproved = function()
        join.login, join.unapproved = "", true
        self.changed:wake()
      end,
    }
    return Tailnet.new(if self.how.adapt ~= nil then self.how.adapt!(options) else options end)
  end

  --- Returns a node for one try of `join`, or false if the join ended meanwhile.
  function next_node(self, join: Join, auth_key?: string): (Tailnet.Node | false) | (nil, Failure)
    local own, ended = self.turn:acquire()
    if own == nil then return nil, ended end
    local _ <close> = Defer.new(function() self.turn:release() end)
    if join.over then return false end
    local taken, why = self:take()
    if join.over then return false end
    if taken == nil then return nil, why end
    join.elsewhere = not taken
    if not taken then return nil, Failure.new(ELSEWHERE) end
    -- Another program had the state until now, and may have left with it.
    if self:choice("on") ~= "yes" then
      join.over = true
      self.now = nil
      self:release()
      self.changed:wake()
      return false
    end
    local node, unmade = self:made(join, auth_key)
    if node == nil then return nil, unmade end
    join.node = node
    return node
  end

  --- Tries to join once. Returns false if the join ended meanwhile.
  function try(self, join: Join, auth_key?: string): (boolean) | (nil, Failure)
    local node, unmade = self:next_node(join, auth_key)
    if node == nil then return nil, unmade end
    if node == false then return false end
    local up, lost = node:up()
    if join.over then return false end
    join.login, join.unapproved = "", false
    if up == nil then
      node:close()
      join.node = nil
      return nil, lost
    end
    return true
  end

  --- Joins the tailnet, and tries again until that succeeds or the member leaves. Returns at once.
  function join(self, auth_key?: string): Join
    self:stop()
    local join: Join = { over = false, joined = false, patience = Clock.monotonic_ns() + WAIT_NS, node = nil, task = nil, elsewhere = false, login = "", unapproved = false, trouble = "", unkeyed = "" }
    self.now = join
    join.task = Poll.spawn(function()
      local pause = RETRY_NS
      while true do
        local up, lost = self:try(join, auth_key)
        if up == false or join.over then return end
        if up ~= nil then
          join.joined, join.trouble, join.unkeyed, join.task = true, "", "", nil
          -- The next start knows the names of the tailnet by this, before its node has joined.
          self:choose({ suffix = join.node!:suffix() })
          local stored, unstored = self:store()
          if stored == nil and self.how.log ~= nil then self.how.log!(unstored.message) end
          self.changed:wake()
          return
        end
        join.trouble = hidden(lost.message, auth_key)
        self.changed:wake()
        if Clock.sleep(pause) == nil or join.over then return end
        pause = math.min(pause * 2, RETRY_MOST_NS)
      end
    end)
    return join
  end

  --- Joins again if the last run was in a tailnet, in a task of [`Poll.run`]. Does not wait for the join. A state that cannot be
  --- read is told by `status`.
  function start(self)
    local loaded, why = self:load()
    if loaded == nil then
      if self.how.log ~= nil then self.how.log!(why.message) end
      return
    end
    if self:choice("on") == "yes" then
      local _ = self:join(if self:choice("keyless") == "yes" then "" else nil end)
    end
  end

  --- Ends the node. The next [`start`] joins again.
  function close(self)
    self:stop()
    self:release()
  end

  function __close(self)
    self:close()
  end

  --- Returns the name that the node asks for.
  function name(self): string
    local name = self:choice("name")
    return if name ~= "" then name else self.how.name or "cosmic" end
  end

  --- Returns the state of this machine on its tailnet, also while no node has joined. Never fails.
  function status(self): (TsNode.Status) | (nil, Failure)
    local join = self.now
    local node = if join ~= nil then join.node else nil end
    if join ~= nil and join.joined and node ~= nil then return node:status() end
    local me: TsNode.Peer = { id = "", host_name = self:name(), dns_name = "", os = "", user_id = 0, addresses = {}, tags = {}, online = false,
      active = false, exit_node = false, exit_node_option = false, relay = "", direct = "" }
    local health: mut {string} = {}
    if join ~= nil then
      if join.trouble ~= "" then
        health[1] = "the last try to join failed, and the next one follows: " .. join.trouble
      end
      if join.unkeyed ~= "" then health[#health + 1] = join.unkeyed end
    end
    local waits = join ~= nil and join.login ~= ""
    return { version = "cosmic.tailnet", backend_state = if waits then "NeedsLogin" elseif join ~= nil and join.unapproved then "NeedsMachineAuth" elseif join ~= nil then "Starting" else "Stopped" end,
      auth_url = if waits then join!.login else nil end, self = me, addresses = {}, tailnet = "", magic_dns_suffix = "", magic_dns = false,
      cert_domains = {}, peers = {}, users = {}, health = health }
  end

  --- Begins the join that `how` asks for, and returns it. Returns the present one if the node runs and `how` changes nothing.
  function begins(self, how: Files.Up): (Join) | (nil, Failure)
    local own, ended = self.turn:acquire()
    if own == nil then return nil, ended end
    local _ <close> = Defer.new(function() self.turn:release() end)
    local taken, untaken = self:take()
    if taken == nil then return nil, untaken end
    if not taken then return nil, Failure.new(ELSEWHERE) end
    local before = self:choice("control")
    local control = how.server or (if before ~= "" then before else CONTROL end)
    local key = how.serverkey or (if control == before then self:choice("control_key") else "" end)
    local trouble: Failure? = nil
    if before ~= "" and control ~= before and self.values["node"] ~= nil then
      trouble = Failure.new("this machine is one of " .. before .. ": `logout` first")
    elseif key ~= "" then
      local fine, why = TailKey.parse_public("machine", key)
      if fine == nil then trouble = why end
    end
    if trouble ~= nil then
      if self.now == nil then self:release() end
      return nil, trouble
    end
    local present = self.now
    if present ~= nil and present.joined and control == before and key == self:choice("control_key") and (how.name == nil or how.name == self:choice("name")) and
        assert(self:status()).backend_state == "Running" then
      return present
    end
    self:choose({ on = "yes", control = control, control_key = key, name = how.name or self:choice("name"), keyless = if how.authkey == "" then "yes" else "" end })
    -- No wait comes before the join starts: another command in between could leave, and this would join again.
    local join = self:join(how.authkey)
    local stored, unstored = self:store()
    if stored == nil then return nil, unstored end
    return join
  end

  --- Joins a tailnet. What `how` leaves out stays as it was.
  function up(self, how: Files.Up): (true) | (nil, Failure)
    local join, unbegun = self:begins(how)
    if join == nil then return nil, unbegun end
    while not join.over and not join.joined and join.login == "" and not join.unapproved and join.trouble == "" do
      local woken, cancelled = self.changed:wait()
      if woken == nil then return nil, cancelled end
    end
    if join.over then return nil, Failure.new("another command ended this join") end
    if join.trouble ~= "" and not join.joined then
      return nil, Failure.new("the last try to join failed, and the next one follows: " .. join.trouble)
    end
    return true
  end

  --- Ends the join, and has `change` change the state that the next start reads. While another program is the node, the state cannot
  --- change: with `quits`, this program then only waits for that one no more.
  function leave(self, quits: boolean, change: function()): (true) | (nil, Failure)
    local own, ended = self.turn:acquire()
    if own == nil then return nil, ended end
    local _ <close> = Defer.new(function() self.turn:release() end)
    local join = self.now
    local waited = join ~= nil and join.elsewhere
    local taken, why = self:take()
    if taken == nil then return nil, why end
    if not taken then
      if not (quits and waited) then return nil, Failure.new(ELSEWHERE) end
      self:stop()
      return true
    end
    self:stop()
    change()
    local stored, unstored = self:store()
    self:release()
    if stored == nil then return nil, unstored end
    return true
  end

  --- Leaves the tailnet. The next join is the same machine again.
  function down(self): (true) | (nil, Failure)
    return self:leave(true, function() self:choose({ on = "" }) end)
  end

  --- Leaves the tailnet, and deletes the keys of this machine and its choices.
  function logout(self): (true) | (nil, Failure)
    return self:leave(false, function() self.values = {} end)
  end

  --- Sends what goes to the internet through the machine `name`, or no longer does for "".
  function exit(self, name: string): (true) | (nil, Failure)
    local join = self.now
    local node = if join ~= nil and join.joined then join.node else nil end
    if node == nil then return nil, Failure.new(AWAY) end
    local chosen, why = node:use_exit_node(if name ~= "" then name else nil end)
    if chosen == nil then return nil, why end
    local address = ""
    if name ~= "" then
      address = node:lookup(name) or name
      -- The person can name the machine by its address.
      for _, one in ipairs(assert(node:status()).peers) do
        for _, its in ipairs(one.addresses) do
          if its == address then name = one.dns_name:match("^[^.]+") or name end
        end
      end
    end
    self:choose({ exit = name, exit_address = address })
    return self:store()
  end

  --- Returns the machine that [`exit`] chose, or "".
  function chosen(self, _: TsNode.Status): (string) | (nil, Failure)
    return self:choice("exit")
  end

  --- Returns the Services of the tailnet. Each has a name in the DNS of the tailnet, and is no machine.
  function services(self): {Files.Service}
    local join = self.now
    local node = if join ~= nil and join.joined then join.node else nil end
    local map = if node ~= nil then node:netmap() else nil end
    if node == nil or map == nil then return {} end
    local dns = map.dns
    local out: mut {Files.Service} = {}
    local seen: mut {string: boolean} = {}
    for _, one in ipairs((if dns ~= nil then Json.array_of(dns["ExtraRecords"]) else nil end) or {}) do
      local name = (Json.string_of((Json.object_of(one) or {})["Name"]) or ""):lower():gsub("%.$", "")
      if name ~= "" and seen[name] ~= true then
        seen[name] = true
        -- As for the machines, a name outside of the suffix is shown whole.
        local first, rest = name:match("^([^.]+)%.(.*)$")
        out[#out + 1] = { name = if first ~= nil and rest == node:suffix() then first else name end, address = node:lookup(name) or "" }
      end
    end
    return out
  end

  --- Returns why the node has not joined yet.
  function waits_for(self, join: Join): string
    if join.login ~= "" then
      return "this machine waits for your approval on its tailnet, at the address in `login`"
    end
    if join.unapproved then return "an admin of the tailnet has to approve this machine" end
    return "this machine has not joined its tailnet yet" .. (if join.trouble ~= "" then ": " .. join.trouble else "" end)
  end

  --- Returns the tailnet as it is now, as a network, or nil while this machine is not in one. It is in none while another program
  --- is the node.
  function network(self): Router.Network?
    local join = self.now
    if join == nil or join.elsewhere then return nil end
    return Router.tailnet{ node = if join.joined then join.node else nil end, suffix = self:choice("suffix"), away = Failure.new(self:waits_for(join)), exit = self:choice("exit") ~= "" }
  end

  --- Waits while the node joins, if that began just now.
  function joins(self)
    while true do
      local join = self.now
      if join == nil or join.joined or join.elsewhere or join.unapproved or join.login ~= "" then
        return
      end
      local left = join.patience - Clock.monotonic_ns()
      if left <= 0 or self.changed:wait(left) == nil then return end
    end
  end

  --- Returns the tailnet as the one network of a router. What the tailnet does not take is outside of it ([`cosmic.net.router`]), so
  --- while this machine is in none, each host is.
  function router(self): Router
    local present: Present = { name = "the tailnet", asks = false,
      now = function(): Router.Network? return self:network() end, joins = function()
        self:joins()
      end }
    return Router.new({ present })
  end

  --- Returns the tailnet for [`Offers.new`]. An offer ends as the member leaves.
  function offers(self): Offers.Network
    local function node(): (Tailnet.Node) | (nil, Failure)
      -- A program can offer its service just after the start.
      self:joins()
      local join = self.now
      if join == nil then return nil, Failure.new(AWAY) end
      if not join.joined or join.node == nil then return nil, Failure.new(self:waits_for(join)) end
      return join.node!
    end
    return {
      listen = function(port: integer): ({Net.Acceptor}) | (nil, Failure)
        local up, away = node()
        if up == nil then return nil, away end
        local one, why = up:listen(port)
        if one == nil then return nil, why end
        return { one }
      end,
      whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
        local up, away = node()
        if up == nil then return nil, away end
        return up:whois(address)
      end,
    }
  end
end

local record Member
  type State = Shapes.State
  type Options = Shapes.Options
  type Membership = Membership
  type Join = Join
end

--- Returns a member that is in no tailnet until [`Membership.start`] or an `up`.
function Member.new(options: Shapes.Options): Membership
  return { how = options, values = {}, held = false, now = nil, changed = Poll.waiters("tailnet: a wait for a join runs only in a task of Poll.run"),
    turn = Poll.lock("tailnet: another command runs"), writes = Poll.lock("tailnet: the state is being stored") }
end

return Member
