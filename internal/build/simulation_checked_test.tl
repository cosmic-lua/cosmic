--- A program that keeps rows in SQLite and serves HTTP over a tailnet, and its clients, on a clock, a network and a disk
--- that one input decides: the network loses, repeats, delays and damages datagrams and goes away for a while, the
--- power goes as a datagram leaves, and the disk is full or fails a sync. Each row the program said it kept is there at
--- the end, whole, and once the faults end the clients end too. `FUZZ_SEED` and `FUZZ_ITERS` pick the faults
--- (cosmic/fuzz.tl); a run that fails is repeated exactly by its `FUZZ_CASE`.

local Clock = require("cosmic.clock")
local type Control = require("cosmic.tailnet.control")
local ControlMap = require("cosmic.tailnet.control_map")
local type DerpMap = require("cosmic.tailnet.derp_map")
local Disk = require("internal.build.disk_fixture")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Hash = require("cosmic.hash")
local HeldClock = require("cosmic.clock.testing")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local type Key = require("cosmic.key")
local type Magicsock = require("cosmic.tailnet.magicsock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Server = require("cosmic.http.server")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.tailnet.store")
local Stream = require("cosmic.stream")
local TailKey = require("cosmic.tailnet.key")
local Tailnet = require("cosmic.tailnet")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ cpu_features = true, requires = { "checked" }, timeout = 60 }

--- How long the clients may take once the input has no more faults.
local HEALTHY_LIMIT <const> = Clock.minutes(5)
local DISK_FAULTS <const>: {string} = { "database_write", "database_sync", "database_truncate", "database_delete" }

--- A node control knows.
local record Known
  id: integer
  key: string
  machine: string
  hostname: string
  mut disco: string
end

--- One run: its faults, and what they act on.
local record World
  --- Draws from the input, 0 once it is used up.
  draw: function(min: integer, max: integer): integer
  --- Draws what a disk keeps through a loss of power: decided by the input too, but with no end.
  disk: Fuzz.Source
  --- When the input was used up, on the held clock; nil before.
  healthy_at: function(): integer?
  --- How many datagrams of 100 meet a fault.
  mut rate: integer
  --- Until when the network carries nothing.
  mut down_until: integer
  known: mut {Known}
  clients: mut {ControlClient}
  socks: mut {string: Sock}
  tmp: string
  --- How the program opens its database.
  open: Sqlite.OpenOptions
  mut life?: Life
  mut lives: integer
  --- Told when the power goes; made in the run.
  mut power?: Poll.Notifier
  --- The digest of each row the program said it kept, by its id.
  kept: mut {integer: string}
  began: integer
  --- When each datagram left and its size, for a run to be held to another of its input.
  trace: mut {string}
  --- The faults that came, by name.
  met: mut {string: boolean}
end

--- A stand-in for control that is always there: it gives each node an address and the map of all.
local class ControlClient is Control.Client
  world: World
  machine: string
  --- The program's run, where the node is its.
  life?: Life
  mut key: string
  turned: Poll.Notifier
  mut stale: boolean
  mut closed: boolean

  function register(self, opts: Control.RegisterOptions): (Control.Registration) | (nil, Failure)
    local key = opts.node.public.bytes
    self.key = key
    local life = self.life
    if life ~= nil and life.remains == nil then life.shown = life.disk:count() end
    local there = false
    for _, n in ipairs(self.world.known) do
      if n.key == key then there = true end
    end
    if not there then
      self.world.known[#self.world.known + 1] = {
        id = #self.world.known + 1, key = key, machine = self.machine, hostname = opts.hostname, disco = "" }
    end
    return { auth_url = "", machine_authorized = true, node_key_expired = false, user_id = 1, login_name = "",
      display_name = "" }
  end

  function poll(self, opts: Control.MapOptions): (true) | (nil, Failure)
    for _, n in ipairs(self.world.known) do
      if n.key == self.key then n.disco = opts.disco.bytes end
    end
    for _, c in ipairs(self.world.clients) do
      c.stale = true
      c.turned:notify_all()
    end
    local session = ControlMap.session(self.key, self.machine)
    while not self.closed do
      if self.stale then
        self.stale = false
        local own = ""
        local peers: mut {string} = {}
        for _, n in ipairs(self.world.known) do
          -- One that registered and has no stream yet is no peer.
          if n.disco == "" then continue end
          local text = assert(Json.encode({
            ID = n.id, StableID = "n" .. tostring(n.id), Name = n.hostname .. ".example.ts.net.", User = 1,
            Key = TailKey.public_text("node", n.key), Machine = TailKey.public_text("machine", n.machine),
            DiscoKey = TailKey.public_text("disco", n.disco), Addresses = { ("100.64.0.%d/32"):format(n.id) },
            Hostinfo = { Hostname = n.hostname, OS = "cosmic" }, MachineAuthorized = true, Cap = 152, HomeDERP = 1,
          }))
          if n.key == self.key then
            own = text
          elseif n.disco ~= "" then
            peers[#peers + 1] = text
          end
        end
        local map = ('{"Node":%s,"Peers":[%s],"Domain":"example.ts.net","DERPMap":{"Regions":{}},"UserProfiles":[],' ..
          '"PacketFilter":[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}]}]}'):format(
            own, table.concat(peers, ","))
        local netmap, why = session:apply(assert(Json.decode_object(map)))
        if netmap == nil then return nil, why end
        if netmap ~= false then opts.on_netmap!(netmap) end
      else
        local ok, why = self.turned:wait()
        if ok == nil then return nil, why end
      end
    end
    return true
  end

  function update(self, _opts: Control.MapOptions): (true) | (nil, Failure)
    local _ = self
    return true
  end

  function set_dns(self, _node: Key.Public, _name: string, _kind: string, _value: string,
                   _timeout_ns?: integer): (true) | (nil, Failure)
    local _ = self
    return nil, Failure.new("no DNS here")
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    self.turned:notify_all()
    return true
  end
end

--- One run of the program, from its start to its end or the loss of its power.
local record Life
  dir: string
  disk: Disk.Record
  db: Sqlite.Handle
  mut node?: Tailnet.Node
  mut listener?: Tailnet.Listener
  --- How many more datagrams leave before the power goes; 0 for a life that is not cut short.
  mut left: integer
  --- The changes of the disk as the program last sent something: what came after, no one has seen.
  mut shown: integer
  --- Where the disk's bytes went when the power did.
  mut remains?: string
end

--- Takes the power from the program: what its disk could hold goes to a new directory.
local function cut_power(world: World, life: Life)
  local remains = life.dir .. ".left"
  local last = life.disk:count() - world.disk:int(0, life.disk:count() - life.shown)
  life.disk:after_power_loss(remains, last, world.disk)
  life.remains = remains
  world.met["power"] = true
  local power = world.power
  if power ~= nil then power:notify_all() end
end

--- A node's socket, on a network with the world's faults.
local class Sock is Tailnet.Sock
  world: World
  public: string
  receive: function(datagram: string, endpoint: string, public?: string)
  --- The program's run, where this is its node's.
  life?: Life
  mut closed: boolean

  function set_derp_map(self, _map: DerpMap.Map)
    local _ = self
  end

  function set_peers(self, _peers: {Tailnet.SockPeer})
    local _ = self
  end

  function deliver(self, datagram: string, public: string, after_ns: integer)
    Poll.spawn(function()
      local _, _ = Clock.sleep(after_ns)
      local to = self.world.socks[public]
      if to ~= nil and not to.closed then to.receive(datagram, "sim:1", self.public) end
    end)
  end

  function send(self, datagram: string, public?: string, _endpoint?: string): boolean
    if public == nil or self.closed then return false end
    local world, life = self.world, self.life
    if life ~= nil then
      if life.remains ~= nil then return false end
      if life.left > 0 then
        life.left = life.left - 1
        if life.left == 0 then
          cut_power(world, life)
          return false
        end
      end
      life.shown = life.disk:count()
    end
    local left = ("%d %d"):format(Clock.monotonic_ns() - world.began, #datagram)
    world.trace[#world.trace + 1] = left
    local after = Clock.ms(5)
    if Clock.monotonic_ns() < world.down_until then return true end
    if world.draw(0, 99) >= 100 - world.rate then
      local fault = world.draw(1, 5)
      if fault == 1 then
        world.met["lost"] = true
        return true
      elseif fault == 2 then
        world.met["repeated"] = true
        self:deliver(datagram, public, after + Clock.ms(world.draw(0, 500)))
      elseif fault == 3 then
        world.met["delayed"] = true
        after = after + Clock.ms(world.draw(1, 3000))
      elseif fault == 4 then
        world.met["damaged"] = true
        local at = world.draw(1, #datagram)
        datagram = datagram:sub(1, at - 1) .. string.char(datagram:byte(at)! ~ (1 << world.draw(0, 7))) ..
          datagram:sub(at + 1)
      else
        world.met["down"] = true
        world.down_until = Clock.monotonic_ns() + Clock.seconds(world.draw(1, 30))
        return true
      end
    end
    self:deliver(datagram, public, after)
    return true
  end

  function endpoints(self): {Tailnet.SockEndpoint}
    local _ = self
    return { { addr = "192.0.2.1:41641", type = "local" } }
  end

  function home_derp(self): integer
    local _ = self
    return 1
  end

  function home_up(self): boolean
    local _ = self
    return true
  end

  function derp_drops(self): {integer: integer}
    local _ = self
    return {}
  end

  function room(self, _public: string): integer
    local _ = self
    return math.maxinteger
  end

  function path(self, _public: string): string?
    local _ = self
    return nil
  end

  function ping(self, _public: string, _timeout_ns?: integer): (Magicsock.Pong) | (nil, Failure)
    local _ = self
    return nil, Failure.timeout("no pong")
  end

  function run(self)
    while not self.closed do
      local slept, _ = Clock.sleep(Clock.seconds(1))
      if slept == nil then return end
    end
  end

  function close(self)
    self.closed = true
    if self.world.socks[self.public] == self then self.world.socks[self.public] = nil end
  end
end

--- A node of the world's tailnet, joining it.
local function join(world: World, hostname: string, state: Tailnet.State | string, life?: Life): Tailnet.Node
  return Tailnet.new({
    hostname = hostname, auth_key = "tskey-auth-sim", control_url = "https://control.test", state = state,
    ephemeral = life == nil, log = function(_line: string) end,
    control = function(o: Control.Options): (Control.Client) | (nil, Failure)
      local client: ControlClient = {
        host = "control.test", version = 152, control_key = TailKey.generate().public, world = world,
        machine = o.machine.public.bytes, life = life, key = "", turned = Poll.notifier(), stale = true, closed = false,
      }
      world.clients[#world.clients + 1] = client
      return client
    end,
    sock = function(o: Tailnet.SockOptions): (Tailnet.Sock) | (nil, Failure)
      local sock: Sock = { world = world, public = o.node.public.bytes, receive = o.receive, life = life, closed = false }
      world.socks[sock.public] = sock
      local on = o.on_endpoints
      if on ~= nil then on(sock:endpoints()) end
      return sock
    end,
  })
end

local function begin_life(world: World, dir: string)
  local disk = Disk.record(dir)
  local db = assert(Sqlite.open(dir .. "/rows.db", world.open))
  assert(db:exec("CREATE TABLE IF NOT EXISTS rows (id INTEGER PRIMARY KEY, body BLOB NOT NULL) STRICT"))
  local life: Life = { dir = dir, disk = disk, db = db, left = world.draw(0, 80), shown = 0 }
  local node = join(world, "app", dir .. "/tailnet", life)
  life.node = node
  life.listener = assert(node:listen(80))
  world.life = life
  world.lives = world.lives + 1
  Poll.spawn(function() local _, _ = node:up(Clock.minutes(1)) end)
end

local function end_life(life: Life)
  local node = life.node
  if node ~= nil then node:close() end
  local _, _ = life.db:close()
  life.disk:close()
end

--- The program's port through all its lives: each accept is of the node there is now.
local class Door is Net.Acceptor
  address: Net.Address
  world: World
  mut closed: boolean

  function accept(self, _timeout_ns?: integer): (Net.Conn) | (nil, Failure)
    while not self.closed do
      local life = self.world.life
      local listener = if life ~= nil and life.remains == nil then life.listener else nil end
      if listener ~= nil then
        local conn, _ = listener:accept()
        if conn ~= nil then return conn end
      end
      local ok, why = Clock.sleep(Clock.ms(200))
      if ok == nil then return nil, why end
    end
    return nil, Failure.closed("the door is closed")
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

--- Keeps the row a request brings, and says so once it is kept.
local function answer(world: World, req: Server.Request): Server.Reply
  local life = world.life
  local id = math.tointeger(tonumber(req.path:match("^/rows/(%d+)$") or ""))
  if life == nil or id == nil then return { status = 404 } end
  local body, _ = Stream.read_all(req.body)
  if body == nil or life.remains ~= nil then return { status = 503 } end
  if world.draw(0, 5) == 5 then
    world.met["disk"] = true
    local _ = testing.fail_at(DISK_FAULTS[world.draw(1, #DISK_FAULTS)]!, world.draw(0, 6))
  end
  local ok, _ = life.db:run("INSERT INTO rows VALUES (?1, ?2) ON CONFLICT (id) DO UPDATE SET body = excluded.body",
    { id, { blob = body } })
  local _ = testing.fail_at()
  if ok == nil then return { status = 500 } end
  return { status = 200, body = Hash.hex_sha256(body) }
end

--- Sends rows `from`, `from + 2`, ... one after another, each until the program says it kept it.
local function send_rows(world: World, node: Tailnet.Node, from: integer, count: integer)
  for i = 0, count - 1 do
    local id = from + 2 * i
    local body = ("row %d. "):format(id):rep(world.draw(1, 5000))
    while world.kept[id] == nil do
      local quiet = world.healthy_at()
      if quiet ~= nil and Clock.monotonic_ns() - quiet > HEALTHY_LIMIT then
        error(("row %d is not kept %d s after the last fault"):format(id, HEALTHY_LIMIT // Clock.seconds(1)), 0)
      end
      local reply, _ = Http.request("PUT", "http://app/rows/" .. tostring(id), {
        body = body, timeout_ns = Clock.seconds(20),
        dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
          return node:dial(host, port, { timeout_ns = Clock.seconds(10) })
        end,
      })
      if reply ~= nil and reply.status == 200 then
        local digest = Hash.hex_sha256(body)
        if reply.body ~= digest then error(("row %d came to the program damaged"):format(id), 0) end
        world.kept[id] = digest
      else
        local _, _ = Clock.sleep(Clock.seconds(1))
      end
    end
  end
end

--- What is wrong with what the program's disk holds after a last loss of power; "" for nothing.
local function wrong(world: World, dir: string): string
  local apps = 0
  for _, n in ipairs(world.known) do
    if n.hostname == "app" then apps = apps + 1 end
  end
  if apps ~= 1 then return ("the program was %d nodes"):format(apps) end
  -- Writable, so that a journal left beside it is rolled back.
  local db <close> = assert(Sqlite.open(dir .. "/rows.db", { writable = true, create = false }))
  local sound = assert(db:one("PRAGMA integrity_check")):text(1)
  if sound ~= "ok" then return sound end
  for id, digest in pairs(world.kept) do
    local row = db:one("SELECT body FROM rows WHERE id = ?1", { id })
    if row == nil then return ("row %d was kept, and is gone"):format(id) end
    if Hash.hex_sha256(row:blob(1)) ~= digest then
      return ("row %d is not what was kept"):format(id)
    end
  end
  return ""
end

local runs = 0

--- Runs what `input` says, the database opened as `open` says: whether all held, and what did not; then its trace.
local function simulate(tmp: string, input: string, open: Sqlite.OpenOptions): boolean, string, {string}
  runs = runs + 1
  local root = ("%s/run%d"):format(tmp, runs)
  assert(Fs.mkdirs(root .. "/app"))
  local source, used = Disk.draws(input), 0
  -- Keys and nonces too are the input's.
  local rng = Rand.new((string.unpack("<i8", Hash.sha256(input))))
  local losses = Rand.new(rng:int(0, 1 << 40))
  local entropy = testing.swap_call("entropy", function(count: integer): string
    return rng:bytes(count)
  end)
  local time <close> = HeldClock.hold({ wall_ns = Clock.seconds(1800000000) })
  local healthy_at: integer? = nil
  local world: World = {
    draw = function(min: integer, max: integer): integer
      used = used + 2
      if used >= #input and healthy_at == nil then healthy_at = Clock.monotonic_ns() end
      return source:int(min, max)
    end,
    disk = { int = function(_self: Fuzz.Source, min: integer, max: integer): integer
      return losses:int(min, max)
    end },
    healthy_at = function(): integer? return healthy_at end,
    rate = 0, down_until = 0, known = {}, clients = {}, socks = {}, tmp = tmp, open = open, lives = 0,
    kept = {}, began = Clock.monotonic_ns(), trace = {}, met = {},
  }
  world.rate = world.draw(0, 40)
  local trouble = ""
  local door: Door = { address = Net.tcp("100.64.0.1", 80), world = world, closed = false }
  local ok, raised = pcall(Server.serve, {
    listening = { door },
    handle = function(req: Server.Request): Server.Reply return answer(world, req) end,
    on_error = function(_trouble: string) end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      local gone = Poll.notifier()
      world.power = gone
      begin_life(world, root .. "/app")
      local power = Poll.spawn(function()
        while true do
          local life = assert(world.life)
          local remains = life.remains
          if remains ~= nil then
            end_life(life)
            if Clock.sleep(Clock.seconds(world.draw(0, 20))) == nil then return end
            begin_life(world, remains)
          elseif gone:wait() == nil then
            return
          end
        end
      end)
      Poll.spawn(function()
        local node = join(world, "client", Store.memory())
        assert(node:up(Clock.minutes(1)))
        local senders: mut {Poll.Task} = {}
        for from = 1, 2 do
          local count = world.draw(1, 3)
          senders[#senders + 1] = Poll.spawn(function()
            local sent, why = pcall(send_rows, world, node, from, count)
            if not sent then trouble = tostring(why) end
          end)
        end
        for _, sender in ipairs(senders) do
          local _, _ = sender:join()
        end
        power:cancel()
        node:close()
        local life = assert(world.life)
        if life.remains == nil then cut_power(world, life) end
        end_life(life)
        server:stop()
      end)
    end,
  })
  local last = world.life
  if last ~= nil then last.disk:close() end
  local _ = testing.swap_call("entropy", entropy)
  for name in pairs(world.met) do
    Fuzz.label(name)
  end
  if world.lives > 1 then Fuzz.label("restarted") end
  if not ok then return false, tostring(raised), world.trace end
  if trouble ~= "" then return false, trouble, world.trace end
  local bad = wrong(world, assert(assert(world.life).remains))
  assert(Fs.remove_tree(root))
  if bad ~= "" then return false, bad, world.trace end
  return true, ("%d lives, %d s"):format(world.lives, time:passed() // Clock.seconds(1)), world.trace
end

local function test_an_input_runs_the_same_each_time(tmp: string)
  local rng = Rand.new(3)
  local first: {string} = {}
  local input = rng:bytes(400)
  for i = 1, 3 do
    local ok, why, trace = simulate(tmp, input, { writable = true, synchronous = "extra" })
    assert(ok, why)
    if i == 1 then first = trace end
    for at = 1, math.max(#first, #trace) do
      assert(trace[at] == first[at], ("datagram %d: %s, then %s"):format(at, tostring(first[at]), tostring(trace[at])))
    end
  end
  assert(#first > 100, tostring(#first))
end

--- A program that says it kept what a loss of power may undo is found out.
local function test_a_row_that_is_not_kept_is_found(tmp: string)
  local rng = Rand.new(1)
  for _ = 1, 30 do
    local ok, why = simulate(tmp, rng:bytes(200), { writable = true, wal = true, synchronous = "normal" })
    if not ok then
      assert(why:find("was kept, and is gone", 1, true) ~= nil, why)
      return
    end
  end
  error("30 runs lost nothing")
end

local function fuzz_rows_kept_over_a_tailnet_with_faults(tmp: string): Fuzz.Target
  local function property(name: string, open: Sqlite.OpenOptions): Fuzz.Property
    return {
      cost = 5, name = name, requires = { "restarted" },
      gen = function(src: Fuzz.Source): string return Fuzz.bytes(src, 600) end,
      check = function(input: string): boolean, string
        local ok, why = simulate(tmp, input, open)
        return ok, why
      end,
    }
  end
  return Fuzz.targets({
    property("simulation, journal", { writable = true, synchronous = "extra" }), property("simulation, wal", { writable = true, wal = true, synchronous = "extra" }),
  })
end
