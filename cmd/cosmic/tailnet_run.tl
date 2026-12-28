--- The parts of `cosmic tailscale` that share one node between commands
--- ([`cmd/cosmic/tailnet.tl`] reads the command line): the unix socket
--- a running proxy also listens at, `run`, which gives a program the
--- proxy's variables, `connect`, a pipe to one port, `forward`, which
--- joins ports of the loopback to ports of the tailnet, and `exec`, which
--- runs a program on another machine.
---
--- THE SOCKET is `proxy.sock` in the node's state, a directory of its
--- user's alone (0700), so it asks for no password. One process at a
--- time runs a node: whoever listens there runs it, and `run` and
--- `connect` go through that one.
---
--- `run` serves a proxy of its own at a port the kernel chose, with a
--- password drawn for that run and given to the program alone, in its
--- environment. What the tailnet does not name goes out by the machine's
--- own network, as a tool given a proxy sends it every connection.
---
--- OpenSSH reads no proxy variable, so `run` gives it a configuration
--- file: the user's own, then a `ProxyCommand` that is `connect`, which
--- finds the run's proxy in [`INSIDE`]. ssh keeps the first value it
--- reads, so a `ProxyCommand` or `ProxyJump` of the user's wins (not one
--- under `Match final`, which ssh reads last).

local Failure = require("cosmic.failure")
local Child = require("cosmic.child")
local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local HttpProxy = require("cosmic.http.proxy")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type Key = require("cosmic.key")
local HostName = require("cosmic.net.host_name")
local NetProxy = require("cosmic.net.proxy")
local Router = require("cosmic.net.router")
local Rand = require("cosmic.rand")
local RelayConfig = require("internal.cosmic.relay_config")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Tailnet = require("cosmic.tailnet")
local Url = require("cosmic.url")
local bare = require("internal.build.bare")
local sys = require("cosmic.sys")
local pipe = require("internal.build.sandbox_connect")

local record shared
  --- The node a command is about.
  record Node
    hostname: string
    --- The state's directory; nil for an ephemeral node, which no other
    --- command shares.
    state?: string
    ephemeral?: boolean
    control_url?: string
    --- The control server's public key; nil to ask it.
    control_key?: Key.Public
    --- The exit node it reaches the internet through; nil for none.
    exit_node?: string
    --- Whether its hostname is kept as the default of later commands once
    --- it has joined: one given, at its default state.
    kept?: boolean
  end
  --- A port of this machine's loopback that `forward` joins to one of the
  --- tailnet's.
  record Route
    --- The port here; 0 for one the kernel chooses.
    at: integer
    host: string
    port: integer
  end
  --- One command's hold of a node, as [`shared.hold`] makes it.
  interface Held
    --- Finds the node, waiting until it is up: whether there is one.
    --- Where that takes longer than `timeout_ns` (nil for no limit),
    --- false, and the search goes on.
    take: function(Held, timeout_ns?: integer): boolean
    --- Connects through the node, found again where its process ended.
    reach: function(Held, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    --- Whether the process it goes through has an exit node carry public
    --- hosts now ([`NetProxy.carries_out`]); nil where that does not answer.
    carries: function(Held): boolean?
    --- Lets the node go, ending one started here.
    close: function(Held)
    --- Whether another process runs the node.
    mut borrowed: boolean
    --- Whether a node it went through had an exit node carry public hosts.
    mut carried: boolean
    --- Why the last [`take`] found none.
    mut why: string
  end
  --- What `run` needs of a node: [`Tailnet.Node`], or a test's.
  interface Joining is Router.Node
    up: function(Joining, timeout_ns?: integer): (true) | (nil, Failure)
    close: function(Joining)
  end
  --- Makes a node, not joined yet.
  type Make = function(of: shared.Node, err: function(line: string)): Joining
  --- The longest a tunnel of the node's own user may go with no byte: an
  --- ssh session is left open for days.
  idle_ns: integer
end

--- How long `connect` and `exec` wait for the far side to take the connection.
local CONNECT_NS <const> = Clock.seconds(30)

shared.idle_ns = Clock.hours(7 * 24)

--- The file that keeps the last hostname given; nil where there is no
--- data directory. No node's state has its name: a hostname holds no dot.
local function last_path(): string?
  local dir, _ = Fs.data_dir("cosmic", { make = false })
  if dir == nil then return nil end
  return dir .. "/tailnet/last.hostname"
end

--- The hostname [`shared.remember`] kept; nil for none.
function shared.last(): string?
  local path = last_path()
  local text = if path ~= nil then Fs.read(path, 256) else nil end
  if text == nil then return nil end
  return text:match("^%w[%w-]*")
end

--- Keeps `hostname` as the default of later commands: a convenience, so
--- a failure is let go.
function shared.remember(hostname: string)
  local path = last_path()
  if path ~= nil then local _, _ = Fs.write(path, hostname .. "\n") end
end

--- The address of the socket the node's running process listens at.
function shared.socket(state: string): Net.Address
  return Net.unix(state .. "/proxy.sock")
end

--- The socket of a node, and the lock its holder has.
local class Claim is Net.Acceptor
  listener: Net.Listener
  --- The lock's descriptor; nil once closed.
  mut lock?: integer

  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    return self.listener:accept(wait_ns)
  end

  --- The socket first: whoever has the lock next makes its own.
  function close(self): (true) | (nil, Failure)
    local lock = self.lock
    if lock == nil then return true end
    self.lock = nil
    local ok, why = self.listener:close()
    local _, _ = sys.close(lock)
    if ok == nil then return nil, why end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- Whether `conn` was accepted at the node's socket, so from its own user.
function shared.is_own(conn: Net.Conn): boolean
  local at, _ = conn:address()
  return at ~= nil and at.kind == "unix"
end

--- Whether a process runs the node of `state` now.
function shared.running(state: string): boolean
  local conn, _ = Net.connect(shared.socket(state), { timeout_ns = Clock.seconds(3) })
  if conn == nil then return false end
  local _, _ = conn:close()
  return true
end

--- Waits until the process that holds the node of `state` serves its
--- socket, which it does once the node is up, telling `err` where that
--- takes long: true, or false and why ("cancelled", or it has ended).
function shared.up(state: string, err: function(line: string)): boolean, Failure
  local conn, why = Net.connect(shared.socket(state), { timeout_ns = Clock.seconds(3) })
  if conn == nil then return false, why end
  local held <close> = conn
  -- A SOCKS5 greeting, which a proxy answers without a dial.
  local sent, unsent = held:write("\5\1\0")
  if sent == nil then return false, unsent end
  held:set_timeout(Clock.seconds(2))
  local early, slow = held:read(2)
  if early == nil and slow.kind == "timeout" then
    err("cosmic: tailscale: waiting for the `cosmic tailscale` that runs this node to join the tailnet")
    held:set_timeout(nil)
    local late, silent = held:read(2)
    if late == nil then return false, silent end
    if late == false then return false, Failure.new("it has ended") end
    return true, Failure.new("")
  end
  if early == nil then return false, slow end
  local answer = early
  if answer == false then return false, Failure.new("it has ended") end
  return true, Failure.new("")
end

--- What [`shared.lock`] says where a process holds the node.
local HELD <const> = "a process holds this node"

--- Whether `why` is [`shared.lock`]'s where a process holds the node.
function shared.taken(why: Failure): boolean
  return why.errno == sys.EAGAIN
end

--- Holds the node of `state` for this process, the directory made where it
--- is missing: the descriptor whose closing lets it go, or nil and why
--- ([`shared.taken`] where a process holds the node). The hold is a lock
--- on the file `lock` in it, which the holder's end lets go however it ends.
function shared.lock(state: string): (integer) | (nil, Failure)
  local made, why = Fs.mkdirs(state, 448)
  if made ~= nil then made, why = Fs.private_dir(state) end
  if made == nil then return nil, why! end
  local path = state .. "/lock"
  local fd, unopened, errno = sys.open(path, sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 384)
  if fd == nil then return nil, Failure.of_errno(errno, unopened, path) end
  local locked, unlocked, errno2 = sys.flock(fd, "exclusive", 0)
  if not locked then
    local _, _ = sys.close(fd)
    if errno2 == sys.EAGAIN or sys.errno_name(errno2) == "ETIMEDOUT" then
      return nil, Failure.system(sys.EAGAIN, nil, HELD)
    end
    return nil, Failure.of_errno(errno2, unlocked, path)
  end
  return fd
end

--- Listens at the node's socket, holding the node ([`shared.lock`], whose
--- failures are its own): a socket file alone cannot tell a holder from
--- what one left.
function shared.listen(state: string): (Net.Acceptor) | (nil, Failure)
  local fd, unlocked = shared.lock(state)
  if fd == nil then return nil, unlocked end
  local listener, refused = Net.listen(shared.socket(state), { mode = 384, stale = "replace" })
  if listener == nil then
    local _, _ = sys.close(fd)
    return nil, refused
  end
  local claim: Claim = { address = listener.address, listener = listener, lock = fd }
  return claim
end

--- Says a line on `err` as this verb's, escaped: it may quote what
--- control, a client or a peer sent.
function shared.sayer(err: function(line: string)): function(line: string)
  return function(line: string)
    err("cosmic: tailscale: " .. bare.escape(line, { strict_utf8 = true }))
  end
end

--- A node as every command starts one: its sign-in URL and its log on `err`.
function shared.node(of: shared.Node, err: function(line: string)): Tailnet.Node
  local say = shared.sayer(err)
  return Tailnet.new{
    hostname = of.hostname, state = of.state, ephemeral = of.ephemeral, control_url = of.control_url,
    control_key = of.control_key, exit_node = of.exit_node,
    on_login_url = function(url: string)
      -- Not opened in `browse`'s browser: its PAC file is not served
      -- until the node is up, which this sign-in is for.
      say("to sign this node in, visit " .. url)
    end,
    log = say,
  }
end

--- Serves `serve` at `listener`, each connection in a task of its own,
--- until the returned function is called, which ends them all.
local function accepting(listener: Net.Acceptor, serve: function(conn: Net.Conn)): function()
  local stopped = false
  local open: mut {Poll.Task: boolean} = {}
  local acceptor = Poll.spawn(function()
    while true do
      local conn, why = listener:accept()
      if conn == nil then
        if stopped or why.kind == "cancelled" then return end
        -- No descriptor left, say: one may close meanwhile.
        local slept, _ = Clock.sleep(Clock.ms(100))
        if not slept then return end
      else
        local task: Poll.Task?
        task = Poll.spawn(function()
          do
            local held <close> = conn
            serve(held)
          end
          open[assert(task)] = nil
        end)
        open[task] = true
      end
    end
  end)
  return function()
    stopped = true
    local _, _ = listener:close()
    acceptor:kill()
    local left: mut {Poll.Task} = {}
    for task in pairs(open) do
      left[#left + 1] = task
    end
    for _, task in ipairs(left) do
      task:kill()
    end
  end
end

--- The variable that names the proxy of the `run` a program is in, as
--- `port:password`: what `connect` goes through there.
local INSIDE <const> = "COSMIC_TAILSCALE_RUN"

--- The dial through the proxy of the `run` this process is in; nil for none.
local function inner(): NetProxy.Dial?
  local port, password = (Env.get(INSIDE) or ""):match("^(%d+):(%x+)$")
  local number = math.tointeger(tonumber(port))
  if number == nil then return nil end
  return NetProxy.through(Net.tcp("127.0.0.1", number), password)
end

--- Whether this process is in a `run`, whose proxy `connect` can use.
function shared.inside(): boolean
  return inner() ~= nil
end

--- `text` as one word of a shell; bare where it can be, as not every
--- rsync reads quotes in `RSYNC_RSH`.
local function quoted(text: string): string
  if text:find("^[%w/._+-]+$") ~= nil then return text end
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

--- The configuration OpenSSH is given in a `run`: the user's and the
--- machine's, then `connect` of the cosmic at `program` for a host they
--- give no way to.
function shared.ssh_config(program: string): string
  return table.concat({
    -- `-F` leaves both of these out.
    "Include ~/.ssh/config",
    "Include /etc/ssh/ssh_config",
    "Match all",
    -- ssh reads `%` in it.
    "  ProxyCommand " .. quoted(program):gsub("%%", "%%%%") .. " tailscale connect %h %p",
    "",
  }, "\n")
end

--- The programs of OpenSSH that take `-F`.
local OPENSSH <const>: {string: boolean} = { ssh = true, scp = true, sftp = true }

--- `argv` with OpenSSH's configuration read from `config`, where it is a
--- program of OpenSSH, and in `env` what has git and rsync do the same
--- unless it names their ssh already. A `-F` of the user's comes later
--- and wins.
function shared.with_ssh(argv: {string}, env: mut {string: string}, config: string): {string}
  local ssh = "ssh -F " .. quoted(config)
  if env["GIT_SSH_COMMAND"] == nil and env["GIT_SSH"] == nil then env["GIT_SSH_COMMAND"] = ssh end
  if env["RSYNC_RSH"] == nil then env["RSYNC_RSH"] = ssh end
  if OPENSSH[Fs.basename(argv[1]!)] ~= true then return argv end
  return { argv[1]!, "-F", config, table.unpack(argv, 2) }
end

--- Serves a proxy over `dial` for the one program `argv`, and runs it to
--- its end with the proxy's variables: its status, as [`run`] gives it.
--- `on_start` is given the program once it runs. Runs in a task.
function shared.launch(dial: NetProxy.Dial, argv: {string}, err: function(line: string),
                       on_start?: function(child: Child.Handle)): integer
  local status: integer = bare.undone
  local own, why = Net.listen(Net.tcp("127.0.0.1", 0))
  if own == nil then
    err("cosmic: tailscale: " .. tostring(why))
    return bare.undone
  end
  local bytes, dry = Rand.entropy(24)
  if bytes == nil then
    err("cosmic: tailscale: " .. tostring(dry))
    return bare.undone
  end
  local token = Codec.hex(bytes)
  local stop = accepting(own, function(conn: Net.Conn)
    NetProxy.serve(conn, {
      dial = NetProxy.or_direct(dial), password = token, timeouts = { idle_ns = shared.idle_ns },
      log = shared.sayer(err),
    })
  end)
  local env = Env.all()
  env["TS_AUTHKEY"] = nil
  env["TS_AUTH_KEY"] = nil
  for name, value in pairs(RelayConfig.proxy_env({}, own.address.port, token)) do
    env[name] = value
  end
  env[INSIDE] = tostring(own.address.port) .. ":" .. token
  local command = argv
  local program, _ = Proc.executable()
  local dir, _ = Fs.mkdtemp("cosmic-tailscale-")
  local _ <close> = Defer.new(function()
    if dir ~= nil then
      local _, _ = Fs.remove_tree(dir)
    end
  end)
  if program ~= nil and dir ~= nil and Fs.write(dir .. "/ssh_config", shared.ssh_config(program)) ~= nil then
    command = shared.with_ssh(argv, env, dir .. "/ssh_config")
  else
    err("cosmic: tailscale: ssh is given no way into the tailnet, as its configuration could not be written")
  end
  -- In this process's group: the terminal's foreground, whose Ctrl-C it gets itself.
  local started, unstarted = Child.start(command, { timeout_ns = Child.FOREVER, env = env, process_group = false })
  if started == nil then
    err("cosmic: tailscale: " .. tostring(unstarted))
    status = 126
  else
    if on_start ~= nil then on_start(started) end
    -- Not `wait`, which ends the program at a signal the guard holds.
    local _, _ = Child.wait_any({ started })
    local result, lost = started:wait()
    if result == nil then
      err("cosmic: tailscale: " .. tostring(lost))
    else
      status = result.code or (128 + (result.signal or 0))
    end
  end
  stop()
  return status
end

--- The node of one `run`: another process's, reached by its socket, or
--- one this run started, which other commands share.
local class Hold is shared.Held
  of: shared.Node
  err: function(line: string)
  make: shared.Make
  --- The way to the node; nil before the first [`take`], and while a
  --- later one is made.
  mut dial?: NetProxy.Dial
  mut node?: shared.Joining
  mut stop_sharing?: function()
  --- The [`take`] under way, which each caller waits for.
  mut taking?: Poll.Task

  --- Finds the node's process and waits until it is up, or else starts
  --- the node here: whether there is a node, and why not in `why`.
  function find(self): boolean
    local state = self.of.state
    local listener: Net.Acceptor? = nil
    while state ~= nil do
      local made, why = shared.listen(state)
      if made ~= nil then
        listener = made
        break
      end
      if not shared.taken(why) then
        self.err("cosmic: tailscale: other commands cannot share this node: " .. tostring(why))
        break
      end
      local up, gone = shared.up(state, self.err)
      if up then
        local dial = NetProxy.through(shared.socket(state))
        local carries, silent = NetProxy.carries_out(dial, Clock.seconds(3))
        if carries ~= nil then
          if carries then self.carried = true end
          self.dial, self.borrowed = dial, true
          return true
        end
        gone = silent
      end
      if gone.kind == "cancelled" or not Clock.sleep(Clock.ms(50)) then
        self.why = "cancelled"
        return false
      end
    end
    local node = self.make(self.of, self.err)
    self.node = node
    local joined, why = node:up()
    if joined == nil then
      self.node = nil
      node:close()
      if listener ~= nil then local _, _ = listener:close() end
      self.why = tostring(why)
      return false
    end
    if self.of.kept == true then shared.remember(self.of.hostname) end
    local dial = Router.new({ Router.tailnet{ node = node } }):dialer()
    self.dial, self.borrowed = dial, false
    if listener ~= nil then
      -- Once the node is up: until then a command that shares it waits.
      self.stop_sharing = accepting(listener, function(conn: Net.Conn)
        NetProxy.serve(conn, { dial = dial, timeouts = { idle_ns = shared.idle_ns } })
      end)
    end
    return true
  end

  --- [`find`], once for all who ask meanwhile.
  function take(self, timeout_ns?: integer): boolean
    local task = self.taking
    if task == nil then
      self.dial = nil
      task = Poll.spawn(function()
        local _ = self:find()
        self.taking = nil
      end)
      self.taking = task
    end
    if task:join(timeout_ns) == nil then self.why = "it has not joined the tailnet yet" end
    return self.dial ~= nil
  end

  --- Connects through the node. Where the process that ran it has ended,
  --- the node is found again, or started here, and asked once more.
  function reach(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local dial, borrowed = self.dial, self.borrowed
    if dial ~= nil then
      local conn, why = dial(host, port, timeout_ns)
      if conn ~= nil then return conn end
      if not borrowed or NetProxy.is_outside(why) then return nil, why end
      -- Another call may have found the node again meanwhile.
      if self.dial == dial and shared.running(self.of.state!) then return nil, why end
    end
    if (self.dial == nil or self.dial == dial) and not self:take(timeout_ns) then
      return nil, Failure.new("no node to reach the tailnet by: " .. self.why)
    end
    return assert(self.dial)(host, port, timeout_ns)
  end

  function carries(self): boolean?
    local dial = self.dial
    if dial == nil or not self.borrowed then return false end
    local carries, _ = NetProxy.carries_out(dial, Clock.seconds(3))
    return carries
  end

  function close(self)
    local task = self.taking
    if task ~= nil then
      task:cancel()
      local _, _ = task:join()
    end
    local stop = self.stop_sharing
    if stop ~= nil then stop() end
    local node = self.node
    if node ~= nil then node:close() end
  end
end

--- A hold of the node `of`, which nothing has looked for yet. `make`
--- stands in for a test's node. Each of its calls runs in a task.
function shared.hold(of: shared.Node, err: function(line: string),
                     make?: shared.Make): shared.Held
  local hold: Hold = { of = of, err = err, make = make or shared.node, dial = nil, borrowed = false, carried = false, node = nil,
    stop_sharing = nil, taking = nil, why = "" }
  return hold
end

--- Dials through `hold` for a program whose other connections go out by
--- the machine's own network ([`NetProxy.or_direct`]). Once a node has had an
--- exit node carry its public hosts, one that has none leaves them
--- unreached: the process that ran the first has ended, or was started
--- again without.
function shared.way(hold: shared.Held): NetProxy.Dial
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local conn, why = hold:reach(host, port, timeout_ns)
    if not HostName.is_local(host) then
      if conn ~= nil or not NetProxy.is_outside(why) then
        -- Another process may hold the node since it was found.
        if not hold.carried and hold:carries() ~= false then hold.carried = true end
      elseif hold.carried and hold:carries() ~= true then
        return nil, Failure.new(host .. ": the proxy that reached the internet through an exit node has ended: " ..
            "start it again")
      end
    end
    if conn == nil then return nil, why end
    return conn
  end
end

--- Runs `argv`, `argv[1]` the program's path, with the proxy's variables
--- until it ends: its status, 128 and the signal's number where one
--- ended it. The node is the one a process already runs, or one started
--- here, which other commands share while the program runs. A SIGHUP or
--- SIGTERM is passed to the program; a SIGINT is not, as a terminal
--- gives it to the program itself. `make` stands in for a test's node.
function shared.run(of: shared.Node, argv: {string}, err: function(line: string),
                    make?: shared.Make): integer
  local guard, unguarded = Signal.guard()
  if guard == nil then
    err("cosmic: tailscale: " .. tostring(unguarded))
    return bare.undone
  end
  local status: integer = bare.undone
  local child: Child.Handle? = nil
  local hold = shared.hold(of, err, make)
  Poll.within(function()
    local working = Poll.spawn(function()
      if hold:take() then
        status = shared.launch(shared.way(hold), argv, err, function(started: Child.Handle)
          child = started
        end)
      elseif guard:count() == 0 then
        shared.sayer(err)(hold.why)
      end
    end)
    local watching = Poll.spawn(function()
      while true do
        local signal, _ = guard:wait()
        if signal == nil then return end
        local running = child
        if running == nil then
          status = 128 + signal
          working:cancel()
        elseif signal ~= 2 then
          local _, _ = running:stop(signal)
        end
      end
    end)
    local _, _ = working:join()
    watching:cancel()
    hold:close()
  end)
  local _, _ = guard:release()
  return status
end

--- Listens at each of `routes` on the loopback and joins each connection
--- to its port of the tailnet, until a signal: 0 then, 5 where the node
--- could not join or a port could not be listened at. The node is found
--- as [`shared.run`] finds it. `on_ready` is given where it listens,
--- in order, once connections are taken.
function shared.forward(of: shared.Node, routes: {shared.Route}, err: function(line: string),
                        make?: shared.Make, on_ready?: function(at: {Net.Address})): integer
  local say = shared.sayer(err)
  local guard, unguarded = Signal.guard()
  if guard == nil then
    say(tostring(unguarded))
    return bare.undone
  end
  local status: integer = bare.undone
  local hold = shared.hold(of, err, make)
  Poll.within(function()
    local listeners: mut {Net.Listener} = {}
    local stops: mut {function()} = {}
    local working = Poll.spawn(function()
      -- Before the node is looked for, so a port in use is found before a sign-in.
      for _, route in ipairs(routes) do
        local listener, why = Net.listen(Net.tcp("127.0.0.1", route.at))
        if listener == nil then
          say(tostring(why))
          return
        end
        listeners[#listeners + 1] = listener
      end
      if not hold:take() then
        if guard:count() == 0 then say(hold.why) end
        return
      end
      local dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
        return hold:reach(host, port, timeout_ns)
      end
      local places: mut {Net.Address} = {}
      for i, listener in ipairs(listeners) do
        local route = routes[i]!
        local stop = accepting(listener, function(conn: Net.Conn)
          NetProxy.forward(conn, route.host, route.port, { dial = dial, log = say, timeouts = { idle_ns = shared.idle_ns } })
        end)
        stops[#stops + 1] = stop
        local at = assert(listener.address.port)
        places[#places + 1] = listener.address
        say(("127.0.0.1:%d is %s:%d; any program on this machine may use it"):format(at, route.host, route.port))
      end
      status = bare.ok
      if on_ready ~= nil then on_ready(places) end
    end)
    local watching = Poll.spawn(function()
      local signal, _ = guard:wait()
      if signal ~= nil then
        status = bare.ok
        working:cancel()
      end
    end)
    local _, _ = working:join()
    if status ~= bare.ok then watching:cancel() end
    local _, _ = watching:join()
    for _, stop in ipairs(stops) do
      stop()
    end
    for _, listener in ipairs(listeners) do
      local _, _ = listener:close()
    end
    hold:close()
  end)
  local _, _ = guard:release()
  return status
end

--- Joins `io` (standard input and output) to `port` of `host` through
--- the process that runs the node of `state`, or the `run` this process
--- is in where nil: 0 once both sides have ended, 5 where the connection
--- failed or no process runs the node.
function shared.connect(state: string?, host: string, port: integer, err: function(line: string), io?: pipe.Io): integer
  local here = io or pipe.standard_io(0, 1)
  local status: integer = bare.undone
  local ok, raised = pcall(Poll.within, function()
    local dial: NetProxy.Dial? = nil
    if state == nil then
      dial = inner()
    elseif shared.up(state, err) then
      dial = NetProxy.through(shared.socket(state))
    end
    if dial == nil then
      err("cosmic: tailscale: no `cosmic tailscale` runs this node now: start `cosmic tailscale proxy` or `browse` first")
      return
    end
    local where = bare.escape(host) .. ":" .. tostring(port)
    local conn, why = dial(host, port, CONNECT_NS)
    if conn == nil then
      err("cosmic: tailscale: " .. where .. ": " .. bare.escape(tostring(why)))
      return
    end
    local carried, trouble = pipe.splice(conn, "", here, function(_: string) end)
    if not carried then
      err("cosmic: tailscale: " .. where .. ": " .. trouble)
      return
    end
    status = bare.ok
  end)
  if here.restore ~= nil then here.restore() end
  if not ok then error(raised, 0) end
  return status
end

--- The dial to `host` through a proxy on this machine that the environment names: that of a `proxy`, of a `run` or of a
--- sandbox. Nil for none, and for a proxy elsewhere, which knows no tailnet of this user's.
local function near(host: string): NetProxy.Dial?
  local chosen, _ = HttpProxy.of("http", host)
  if chosen == nil or chosen.scheme == "https" or not Url.loopback(chosen.host) then return nil end
  return function(to: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local deadline = Clock.monotonic_ns() + timeout_ns
    local conn, gone = Net.dial(chosen.host, chosen.port, { timeout_ns = timeout_ns })
    if conn == nil then
      return nil, Failure.within(gone, "the proxy that " .. chosen.variable .. " names")
    end
    local made, why = HttpProxy.tunnel(conn, chosen, to, port, deadline)
    if made == nil then
      local _, _ = conn:close()
      return nil, Failure.within(why, "the proxy that " .. chosen.variable .. " names")
    end
    return conn
  end
end

--- Whether the environment names a proxy on this machine that reaches `host`.
function shared.proxied(host: string): boolean
  return near(host) ~= nil
end

--- What a program of another machine reads: `io`'s input.
local class Typed is Stream.Reader
  io: pipe.Io

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local bytes, why = self.io.read()
    if bytes == nil then return nil, Failure.new(why) end
    if bytes == "" then return false end
    return bytes
  end

  function close(self): (true) | (nil, Failure) return true end
end

--- Whether the descriptor `fd` is one to read. Standard input may be closed, or write-only, as nohup makes it.
local function can_read(fd: integer): boolean
  local status, _ = sys.fd_status(fd)
  return status ~= nil and (status & (sys.O_WRONLY | sys.O_RDWR)) ~= sys.O_WRONLY
end

--- Runs the program `words` of cosmic on the machine that `cosmic tailscale machine` serves at `port` of `host`, with
--- `out`'s input and output and `complaints`' output for its own (this process's where nil), and returns its status; 5
--- where the machine is not reached, or is lost. It goes through the proxy that the environment names where `of` is nil
--- ([`shared.proxied`]), and else through the node, found as [`shared.run`] finds it. A SIGHUP, SIGINT or SIGTERM is
--- passed to the program. `make` stands in for a test's node.
function shared.exec(of: shared.Node?, host: string, port: integer, words: {string}, err: function(line: string),
                     make?: shared.Make, out?: pipe.Io, complaints?: pipe.Io): integer
  local say = shared.sayer(err)
  local guard, unguarded = Signal.guard()
  if guard == nil then
    say(tostring(unguarded))
    return bare.undone
  end
  local here, beside = out or pipe.standard_io(0, 1), complaints or pipe.standard_io(0, 2)
  local status: integer = bare.undone
  local hold = if of ~= nil then shared.hold(of, err, make) else nil end
  local ok, raised = pcall(Poll.within, function()
    local signals: Channel.Queue<integer> = Channel.new({ capacity = math.maxinteger })
    local runs = false
    local working = Poll.spawn(function()
      local dial: NetProxy.Dial? = nil
      if hold == nil then
        dial = near(host)
      elseif hold:take() then
        dial = function(to: string, at: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
          return hold:reach(to, at, timeout_ns)
        end
      end
      if dial == nil then
        if guard:count() == 0 then
          say(if hold ~= nil then hold.why else "no proxy reaches " .. host end)
        end
        return
      end
      local where = host .. ":" .. tostring(port)
      local made, unmade = dial(host, port, CONNECT_NS)
      if made == nil then
        if guard:count() == 0 then say(where .. ": " .. tostring(unmade)) end
        return
      end
      local conn <close> = made
      -- The dial's limit: a program may be quiet for longer.
      conn:set_timeout(nil)
      runs = true
      local typed: Typed = { io = here, skip = nil }
      local ended, why = Machine.call(conn, conn, {
        start = { words = words }, input = if out ~= nil or can_read(0) then typed else nil end, signals = signals,
        output = function(fd: integer, bytes: string): (true) | (nil, Failure)
          local put, unput = (if fd == 2 then beside else here end).write(bytes)
          if not put then return nil, Failure.new(unput) end
          return true
        end,
      })
      if ended == nil then
        say(where .. ": " .. tostring(why))
      else
        status = ended
      end
    end)
    local watching = Poll.spawn(function()
      while true do
        local signal, _ = guard:wait()
        if signal == nil then return end
        if runs then
          local _, _ = signals:send(signal)
        else
          status = 128 + signal
          working:cancel()
        end
      end
    end)
    local _, _ = working:join()
    watching:cancel()
    if hold ~= nil then hold:close() end
  end)
  for _, io in ipairs({ beside, here }) do
    if io.restore ~= nil then io.restore() end
  end
  local _, _ = guard:release()
  if not ok then error(raised, 0) end
  return status
end

return shared
