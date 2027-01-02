--- The relay process that [`cosmic.child`] starts beside a child whose policy grants `connect`: its program, its policy,
--- and what it says as it starts.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local type RelayConfig = require("internal.cosmic.relay_config")
local type Rules = require("cosmic.sandbox")
local type TsStatus = require("cosmic.tailscale.node")
local type RawSocket = require("internal.cosmic.socket")
local type RelayRouteServe = require("internal.cosmic.relay_route")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local Stream = require("cosmic.stream")
local Clock = require("cosmic.clock")
local isatty = sys.isatty
local raw = require("internal.cosmic.process")
local Hold = require("cosmic.child.hold")
local type Held = Hold.Held
local RELAY_MAIN = Hold.RELAY_MAIN
local RELAY_CREDENTIAL_MAIN = Hold.RELAY_CREDENTIAL_MAIN
local relay_held = Hold.relay_held
local ChildOptions = require("cosmic.child.options")
local ChildHandle = require("cosmic.child.handle")
local type RelayLog = ChildOptions.RelayLog
local type Options = ChildOptions.Options
local type Handle = ChildHandle.Handle

--- Returns nil and a [`Failure`] of `why` under this module's name, for module failures rather than system call
--- errors.
local refuse <const> = Failure.refuser("child")

--- What a start needs from the relay before starting the program, so that a start that cannot prepare one fails with
--- nothing running.
local record RelayPrep
  --- The directory holding the database the relay runs on, which the start
  --- removes once the relay has opened it.
  dir: string
  --- The policy the relay's process is started under.
  policy: Rules.Policy
  --- The relay's config, one line of query text ([`RelayConfig.encode`]).
  config: string
  --- Where its decision lines go.
  log: RelayLog | integer
  --- What the relay is told and handed. The start closes it if the relay never starts; the relay's handle closes it
  --- once the relay has started.
  handover: RelayConfig.Handover
  --- Whether the relay is held by Seatbelt and listens on the host's
  --- loopback itself, as on macOS ([`internal.cosmic.relay_config`]'s `listeners`).
  seatbelt: boolean
  --- The token the program presents to a relay on the host's loopback. Nil on Linux, where listeners are in the
  --- program's own network.
  token?: string
  --- The host loopback port that a Seatbelt relay listens on. Nil on Linux.
  port?: integer
  --- The channel over which the relay asks this process for routed connections. Set when the start routes a target
  --- ([`Child.Options.routes`] or a tailnet node) or is asked about other targets ([`Child.Options.ask_connect`]).
  route?: RelayRoute
end

--- The channel over which a relay asks this process for routed connections ([`internal.cosmic.relay_route`]), and
--- what makes them.
local record RelayRoute
  --- This process's end, which [`serve_route`] serves.
  mine: RawSocket.Socket
  --- The relay's end, handed at [`ROUTE_FD`] and closed here once the
  --- relay holds it.
  theirs: RawSocket.Socket
  --- Called with the reason when a connection fails ([`Child.Options.route_failed`]).
  failed?: RelayRouteServe.Failed
  --- Makes each connection and refuses targets that are not routed.
  dial: RelayRouteServe.Dial
  --- Callback asked about a target that no grant matches ([`Child.Options.ask_connect`]).
  decide?: RelayRouteServe.Decide
  --- Whether `mine` is served, and so closed by the task serving it.
  mut serving: boolean
end

--- The database a relay runs on, in a directory of its own.
local record RelayProgram
  dir: string
  path: string
  --- The SHA-256 of the file, in hex, which the start holds it to.
  digest: string
end

--- A started relay process and its standard output line reader, which the start reads through two stages.
local record RelayLaunch
  handle: Handle
  lines: Stream.Lines
end

--- What starts the relay process of a prepared relay, with the channel its listeners come through.
local type Begin = function(prep: RelayPrep, channel: integer?): RelayLaunch?, string

--- The relay that `start`'s held child uses to reach the network, started before the program. Holds its
--- preparation, the program's end of the channel it waits on (Linux), and the relay's launch, each nil if `held`
--- names no relay. Returns nil and a reason if the relay cannot start, ending everything it created.
local record StartedRelay
  prep: RelayPrep?
  channel: {integer}?
  early: RelayLaunch?
end

local record ChildRelay
  type Begin = Begin
  type Handle = Handle
  type Held = Held
  type Options = Options
  type RelayLog = RelayLog
  type RelayRoute = RelayRoute
  type StartedRelay = StartedRelay
  RELAY_READY_NS: integer
  type RelayPrep = RelayPrep
  type RelayLaunch = RelayLaunch
end

--- How long a relay has to report that it is serving after it starts.
local RELAY_READY_NS <const> = Clock.seconds(30)
ChildRelay.RELAY_READY_NS = RELAY_READY_NS

--- The descriptor for the relay's end of the route channel: past its listener channel (3) on Linux, and past its two
--- listeners (3 and 4) on macOS.
local ROUTE_FD <const> = 5

--- Seals `main` ([`RELAY_MAIN`] or [`RELAY_CREDENTIAL_MAIN`]) and its dependencies into a dedicated directory. The
--- directory is readable and searchable by the user that a root caller's program runs as (unlike the 0700 directory
--- [`StartFiles.mkdtemp`] creates). The start removes the directory once the relay opens the database, before the
--- program exists. Returns nil and a reason if this program does not carry the module or cannot write the database.
local function seal_relay(main: string): RelayProgram?, string
  local found, names = pcall(Store.closure, { main })
  if not found then
    return nil, "this program does not carry " .. main .. ", the relay's program (" ..
      (tostring(names):gsub("^.-:%d+: ", "")) .. "): a policy with connect needs a program that has it"
  end
  local made, dir_trouble = require("internal.cosmic.start_files").mkdtemp("cosmic-relay-")
  if made == nil then return nil, tostring(dir_trouble) end
  local dir: string = made
  local function fail(why: string): nil, string
    local _, _ = Fs.remove_tree(dir)
    return nil, why
  end
  local searchable, search_trouble = sys.chmod(dir, 0x1ed)
  if not searchable then return fail(dir .. ": " .. search_trouble) end
  local path = dir .. "/relay.db"
  -- Omit the CA roots that the closure pulls in: a relay either forwards bytes without checking peers or is told whom
  -- to trust ([`RelayConfig.Config`]'s `trust`).
  local sealed, digest, seal_trouble = pcall(function(): string?, string
    local sealed_digest, why = Store.seal(names, path, { main = main, data = false })
    if sealed_digest == nil then return nil, tostring(why) end
    return sealed_digest, ""
  end)
  if not sealed then return fail(main .. ": " .. (tostring(digest):gsub("^.-:%d+: ", ""))) end
  if not digest is string then return fail(path .. ": " .. tostring(seal_trouble)) end
  local shared, share_trouble = sys.chmod(path, 0x1a4)
  if not shared then return fail(path .. ": " .. share_trouble) end
  return { dir = dir, path = path, digest = digest }, ""
end

--- Returns a hex token of 32 random bytes from the system's secure source for a relay on the host's loopback, which
--- every user on the host can reach. Returns nil and a reason if the source fails.
local function relay_token(): string?, string
  local bytes, why = sys.entropy(32)
  if bytes == nil then return nil, "the relay's token: " .. why end
  return (bytes:gsub(".", function(byte: string): string
    return ("%02x"):format(byte:byte()!)
  end)), ""
end

--- Plans the route needed by the merged policy's `connect` using [`internal.cosmic.route_plan`], from `opts` and the
--- node's `status` as read by the start. Binds the route into `handover`: its descriptor at [`ROUTE_FD`], its
--- config's `routed`, `asks` and `route_fd`, and its `close` (which closes both ends if the route is not yet served).
--- Returns nil and "" if nothing is routed or asked, or nil and a reason on failure.
local function relay_route(connect: {string}, opts: Options, status: TsStatus.Status?,
                           handover: RelayConfig.Handover): RelayRoute?, string
  local plan, plan_trouble = require("internal.cosmic.route_plan").of(connect, { routes = opts.routes, node = opts.tailnet,
    status = status, suffix = opts.tailnet_suffix })
  if plan == nil then return nil, plan_trouble end
  local routed = plan.routed
  local decide = opts.ask_connect
  if #routed == 0 and decide == nil then return nil, "" end
  if not Poll.in_task() then
    if decide ~= nil then
      return nil, "ask_connect is answered by this process, which serves the relay in a task of Poll.run: start the child in one"
    end
    local how = if plan.own == 0 then "goes through this process's tailnet node, which serves" else
      "is routed by this process, which serves" end
    return nil, "connect \"" .. routed[1]! .. "\" " .. how .. " the relay in a task of Poll.run: start the child in one"
  end
  local pair, pair_trouble = require("internal.cosmic.socket").pair()
  if pair == nil then return nil, "the relay's route: " .. pair_trouble end
  local mine, theirs = assert(pair[1]), assert(pair[2])
  local route: RelayRoute = { mine = mine, theirs = theirs, serving = false, dial = plan.dial, failed = opts.route_failed,
    decide = decide }
  handover.fds[ROUTE_FD] = theirs:fd()
  handover.config.route_fd = ROUTE_FD
  if #routed > 0 then handover.config.routed = routed end
  if decide ~= nil then handover.config.asks = true end
  local closing = handover.close
  handover.close = function()
    closing()
    local _, _ = theirs:close()
    if not route.serving then local _, _ = mine:close() end
  end
  return route, ""
end

--- Prepares what a relay needs before starting a program for a policy with `connect`: the host's own addresses, the
--- sealed database, and the config. Under Seatbelt (`seatbelt`), this also includes listeners on the host's loopback
--- and a token. Returns nil and a reason on failure, with nothing left running.
local function prepare_relay(connect: {string}, opts: Options, held: Held, seatbelt: boolean): RelayPrep?, string
  local status, credentials = held.tailnet_status, held.credentials or {}
  local Relay = require("internal.cosmic.relay_config")
  local RelayStarter = require("internal.cosmic.relay_start")
  -- A descriptor given as the relay's log becomes the relay's standard error. Like any sandboxed process, the relay
  -- refuses a terminal there, so report that naming the option rather than the relay's start. Descriptors this
  -- program keeps for itself raise when checked because every binding refuses them.
  local logged = opts.relay_log
  if logged is integer then
    local looked, terminal = pcall(isatty, logged)
    if not looked then
      return nil, "relay_log " .. tostring(logged) .. " is a descriptor this program keeps for itself"
    elseif terminal then
      return nil, "relay_log " .. tostring(logged) .. " is a terminal, which a sandboxed relay may not hold as its " ..
        "standard error: give a pipe, or \"inherit\" where this process's standard error is not one"
    end
  end
  -- The host's own addresses are read once, here: an address the host gains
  -- while the program runs is not refused by this relay.
  local trust: string? = nil
  if #credentials > 0 then
    local pem, trust_trouble = RelayStarter.trust()
    if pem == nil then return nil, trust_trouble end
    trust = pem
  end
  local addresses, address_trouble = Relay.host_addresses()
  if addresses == nil then return nil, address_trouble end
  local token: string?
  if seatbelt then
    local drawn, token_trouble = relay_token()
    if drawn == nil then return nil, token_trouble end
    token = drawn
  end
  local program, seal_trouble = seal_relay(if #credentials > 0 then RELAY_CREDENTIAL_MAIN else RELAY_MAIN end)
  if program == nil then return nil, seal_trouble end
  local handover, handover_trouble = RelayStarter.handover(connect, addresses)
  if handover == nil then
    local _, _ = Fs.remove_tree(program.dir)
    return nil, handover_trouble
  end
  local port: integer?
  if seatbelt then
    local held_port, loopback_trouble = RelayStarter.hold_loopback(handover)
    if held_port == nil then
      local _, _ = Fs.remove_tree(program.dir)
      return nil, loopback_trouble
    end
    port = held_port
  end
  local asked_log = opts.relay_log
  local log: RelayLog | integer = if asked_log ~= nil then asked_log else "null" end
  local config = handover.config
  config.log = if log == "null" then "null" else "stderr" end
  config.token = token
  if trust ~= nil then
    local pair = assert(held.pair, "a start with credentials has their hosts' certificate")
    config.credentials, config.trust, config.cert, config.cert_key = credentials, trust, pair.cert, pair.key
  end
  -- `program.digest` is the hex SHA-256 [`Store.seal`] hashed the file to,
  -- which is what `$.database.sha256` holds; [`Rules.union`] checks it anyway.
  local policy = RelayStarter.policy(program.path, program.digest, seatbelt)
  local route, route_trouble = relay_route(connect, opts, status, handover)
  if route_trouble ~= "" then
    local _, _ = Fs.remove_tree(program.dir)
    handover.close()
    return nil, route_trouble
  end
  return { dir = program.dir, policy = policy, config = Relay.encode(config), log = log,
    handover = handover, seatbelt = seatbelt, token = token, port = port, route = route }, ""
end

--- Starts serving `prep`'s route, if it has one, once the relay holds its end. Serves this process's end in a task
--- until the relay exits and closes its end.
local function serve_route(prep: RelayPrep)
  local route = prep.route
  if route == nil then return end
  route.serving = true
  local _, _ = route.theirs:close()
  local mine, dial, failed, decide = route.mine, route.dial, route.failed, route.decide
  Poll.spawn(function()
    require("internal.cosmic.relay_route").serve(mine:fd(), dial, nil, failed, decide)
    local _, _ = mine:close()
  end)
end

--- Removes the database `prep` sealed, which the relay has opened or never
--- will.
local function abandon_relay(prep: RelayPrep?)
  if prep ~= nil then
    local _, _ = Fs.remove_tree(prep.dir)
  end
end

--- Kills `relay` at once and closes its handover when a start does not proceed.
function ChildRelay.kill_relay(relay: Handle)
  local _, _ = sys.kill(ChildHandle.target(relay), sys.SIGKILL)
  local _, _ = ChildHandle.end_or_kill(relay)
  local _handover = relay._handover
  if _handover ~= nil then _handover.close() end
end

--- Returns the error message when a relay ends without the line a start waits for. The message reports `how` the
--- relay ended and `read_trouble` for why its output failed.
local function relay_ended(relay: Handle, read_trouble: string, log: RelayLog | integer): string
  local ended, _ = ChildHandle.end_or_kill(relay)
  -- This process's task was cancelled as it waited; the relay did nothing.
  if read_trouble == Poll.CANCELLED then return Poll.CANCELLED end
  local signal = if ended ~= nil then ended.signal else nil end
  local how = if signal ~= nil then "signal " .. tostring(signal) else
    "status " .. (if ended ~= nil and ended.code ~= nil then tostring(ended.code) else "unknown" end) end
  return "the relay ended (" .. how .. ") before it served" ..
    (if read_trouble ~= "" then ": " .. read_trouble else "" end) ..
    (if log ~= "null" then "" else "; start with relay_log = \"inherit\" to see why" end)
end

--- Reads the relay's next line and expects `wanted`. Returns true on a match, or false and a reason after ending the
--- relay. If the relay wrote `error: why`, returns why.
function ChildRelay.relay_says(launch: RelayLaunch, wanted: string, log: RelayLog | integer): boolean, string
  local line, read_trouble = launch.lines:next()
  if line == wanted then return true, "" end
  if line is string then
    ChildRelay.kill_relay(launch.handle)
    return false, (line:gsub("^error: ", ""))
  end
  return false, relay_ended(launch.handle, if read_trouble ~= nil then tostring(read_trouble) else "" end, log)
end

--- Returns nil and a failure for a relay `trouble`, with kind "cancelled" if the starting task was cancelled.
function ChildRelay.relay_refused(trouble: string): nil, Failure
  if trouble == Poll.CANCELLED then return nil, Failure.cancelled("child: start: " .. trouble) end
  return refuse("start: sandbox: relay: " .. trouble)
end

--- Waits for the relay to report that it is serving, which it does once the program's listeners have reached it.
--- Clears the relay's deadline afterward so it lives as long as the program does.
function ChildRelay.await_relay(launch: RelayLaunch, log: RelayLog | integer): boolean, string
  local said, why = ChildRelay.relay_says(launch, "ready", log)
  if not said then return false, why end
  launch.handle._deadline = nil
  return true, ""
end

function ChildRelay.start_relay(held: Held, opts: Options, begin: Begin): StartedRelay?, string
  local held_relay = held.relay
  local prep: RelayPrep?
  local channel: {integer}?
  local early: RelayLaunch?
  if held_relay ~= nil and held.seatbelt == true then
    -- The relay starts first on the listening sockets bound during preparation. It opens its database, which is then
    -- removed, and serves before the program exists. The program's profile and environment name its port.
    local made, relay_trouble = prepare_relay(held_relay, opts, held, true)
    if made == nil then
      return nil, relay_trouble
    end
    prep = made
    local began_ok, began, began_trouble = pcall(begin, made, nil)
    local launched: RelayLaunch? = if began_ok then began else nil end
    local launch_trouble = if began_ok then began_trouble else tostring(began) end
    abandon_relay(made)
    local started = launched
    if started ~= nil then
      local awaited, served, await_trouble = pcall(ChildRelay.await_relay, started, made.log)
      if not awaited then
        ChildRelay.kill_relay(started.handle)
        launched, launch_trouble = nil, tostring(served)
      else
        launch_trouble = await_trouble
        if not served then launched = nil end
      end
    end
    local served_relay = launched
    if served_relay ~= nil then
      launch_trouble = relay_held(held, assert(made.port), assert(made.token))
      if launch_trouble ~= "" then
        ChildRelay.kill_relay(served_relay.handle)
        launched = nil
      end
    end
    if launched == nil then
      made.handover.close()
      return nil, launch_trouble
    end
    -- The program gets no descriptor of the relay's listeners. Seatbelt does not refuse accept() on an inherited
    -- listener, and any host user can connect to the port. Inheriting it would give the program a path that bypasses
    -- both the token and the relay. This process keeps the handover's listener descriptors until the program settles,
    -- so the port its profile reaches stays bound after the relay dies (`Relays.lost` of [`cosmic.child.handle`]). The program and its process
    -- group end with this process (`ends_with_parent`). Otherwise the program would outlive this process, and once
    -- the relay ends (when its standard input closes), another process could bind the port that the program's profile
    -- still reaches. TODO: a descendant that leaves the group or outlives the program still reaches the port;
    -- core/sandbox_rules.c's `watch_parent` says what ending it needs.
    early = launched
  elseif held_relay ~= nil then
    -- The relay starts first and opens its database before the program
    -- exists: the database is then removed, so no program can swap it
    -- while the relay opens it. The relay waits for the program's
    -- listeners on its end of this channel.
    local made, relay_trouble = prepare_relay(held_relay, opts, held, false)
    if made == nil then
      return nil, relay_trouble
    end
    prep = made
    local pair, pair_trouble = raw.stream_pair()
    if pair == nil then
      abandon_relay(made)
      made.handover.close()
      return nil, pair_trouble
    end
    channel = pair
    local began_ok, began, began_trouble = pcall(begin, made, pair[2])
    local launched: RelayLaunch? = if began_ok then began else nil end
    local launch_trouble = if began_ok then began_trouble else tostring(began) end
    local _, _ = sys.close(pair[2]!)
    abandon_relay(made)
    if launched == nil then
      local _, _ = sys.close(pair[1]!)
      made.handover.close()
      return nil, launch_trouble
    end
    early = launched
  end
  if prep ~= nil then serve_route(prep) end
  return { prep = prep, channel = channel, early = early }, ""
end

return ChildRelay
