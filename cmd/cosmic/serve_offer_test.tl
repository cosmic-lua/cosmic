--- [`cmd.cosmic.serve_offer`]: the offer, on a stand-in for a tailnet.

local ServeOffer = require("cmd.cosmic.serve_offer")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Offers = require("cosmic.tailscale.offers")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Service = require("cosmic.service")
local Tailscale = require("cosmic.tailscale")
local type TsNode = require("cosmic.tailscale.node")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

--- Returns what tailscaled says of its node, which has the address of the loopback.
local function status(state: string, address: string): string
  local mack: Json.Value = { ID = "nMACK", HostName = "mack", DNSName = "mack.tail1.ts.net.", OS = "linux", UserID = 1,
    TailscaleIPs = Json.array({ address }), Online = true, Active = false, ExitNode = false, ExitNodeOption = true, Relay = "", CurAddr = "" }
  return assert(Json.encode({ Version = "1.106.6", BackendState = state, AuthURL = "", Self = mack,
    TailscaleIPs = Json.array({ address }), Health = Json.null, MagicDNSSuffix = "tail1.ts.net", Peer = Json.null }))
end

--- The offer waits for the tailnet, ends while this computer is in none, leaves addresses that it lost, and comes back if
--- it ends.
local function test_the_offer_stays(tmp: string)
  local port: integer
  do
    local one <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    port = one.address.port!
  end
  local state, address = "Stopped", "127.0.0.1"
  local there = false
  assert(Server.serve{
    listeners = { Net.unix(tmp .. "/t.sock") },
    handle = function(_: Server.Request): Server.Reply
      return { status = 200, body = status(state, address) }
    end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local _ <close> = Defer.new(function() server:stop() end)
        local function connect(): (Tailscale.Client) | (nil, Failure)
          if not there then return nil, Failure.new("no tailscaled") end
          return Tailscale.connect({ socket = tmp .. "/t.sock" })
        end
        local offers <close> = Offers.new(Offers.daemon(connect), tmp)
        local said: mut {string} = {}
        local keeper = Poll.spawn(function()
          ServeOffer.keep(connect, offers, { name = "claude", port = port, every = Clock.ms(1),
            say = function(line: string) said[#said + 1] = line end })
        end)
        local function wait_for(words: string)
          local deadline = Clock.monotonic_ns() + Clock.seconds(10)
          while (said[#said] or ""):find(words, 1, true) == nil do
            assert(Clock.monotonic_ns() < deadline, words .. ", not " .. (said[#said] or "nothing"))
            assert(Clock.sleep(Clock.ms(1)))
          end
        end
        local function connects(): boolean
          local near, _ = Net.connect(Net.tcp("127.0.0.1", port))
          if near == nil then return false end
          local _, _ = near:close()
          return true
        end
        wait_for("no answer from Tailscale, trying again: no tailscaled")
        there = true
        wait_for("not in a tailnet now")
        assert(not connects())
        do
          local _taken <close> = assert(Net.listen(Net.tcp("127.0.0.1", port)))
          state = "Running"
          wait_for("not offered, trying again")
        end
        local offered = ("offered at tcp://mack.tail1.ts.net:%d"):format(port)
        wait_for(offered)
        assert(connects())
        state = "Starting"
        wait_for("waiting for Tailscale")
        assert(connects(), "the offer ended while Tailscale starts")
        state = "Stopped"
        wait_for("not in a tailnet now")
        assert(not connects())
        state = "Running"
        wait_for(offered)
        assert(#said == 7, table.concat(said, "\n"))
        assert(offers:stop("claude"))
        local deadline = Clock.monotonic_ns() + Clock.seconds(10)
        while not connects() do
          assert(Clock.monotonic_ns() < deadline, "the offer did not come back")
          assert(Clock.sleep(Clock.ms(1)))
        end
        address = "192.0.2.1"
        wait_for("not offered, trying again")
        assert(not connects(), "the old address still has the offer")
        address = "127.0.0.1"
        wait_for(offered)
        keeper:cancel()
      end)
    end,
  })
end

--- What a stand-in for a node has.
local record Joined
  mut up: boolean
  mut listener?: Net.Acceptor
end

--- Returns a stand-in for a node that cannot join if `refused` is not "". The loopback is its tailnet.
local function node_of(is: Joined, refused: string): ServeOffer.Node
  local own: TsNode.Peer = { id = "nAGENT", host_name = "agent", dns_name = "agent.tail1.ts.net", os = "", user_id = 1, addresses = { "100.64.0.9" }, tags = {},
    online = true, active = false, exit_node = false, exit_node_option = false, relay = "", direct = "" }
  return {
    up = function(): (true) | (nil, Failure)
      if refused ~= "" then return nil, Failure.new(refused) end
      is.up = true
      return true
    end,
    listen = function(_: integer): (Net.Acceptor) | (nil, Failure)
      assert(is.up, "it listens before the node is up")
      local listener, why = Net.listen(Net.tcp("127.0.0.1", 0))
      if listener == nil then return nil, why end
      is.listener = listener
      return listener
    end,
    whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
      return { node = { id = 1, stable_id = "nNEO", name = "neo", host_name = "neo", os = "macos", user_id = 1, addresses = { address }, tags = {} },
        user = { id = 1, login_name = "ann@example.com", display_name = "Ann" }, tagged = false, caps = {}, own = false }
    end,
    status = function(): (TsNode.Status) | (nil, Failure)
      return { version = "", backend_state = "Running", addresses = { "100.64.0.9" }, health = {}, tailnet = "", magic_dns_suffix = "tail1.ts.net",
        magic_dns = true, cert_domains = {}, peers = {}, users = {}, self = own }
    end,
    close = function()
      local listener = is.listener
      if listener ~= nil then local _, _ = listener:close() end
      is.up = false
    end,
  }
end

--- A node of its own gives the service to the callers of the tailnet by their login. Another one comes after one that could not join,
--- and after one that ended, and the last one leaves with the command.
local function test_a_node_of_its_own(tmp: string)
  Poll.run(function()
    local _served <close> = assert(Directory.listen(Net.unix(tmp .. "/agent.sock"), function(path: string, user: string): Directory.File?
      return Service.readme("for " .. user .. "\n")(path, user)
    end))
    local nodes: mut {Joined} = {}
    local said: mut {string} = {}
    local keeper = Poll.spawn(function()
      ServeOffer.join(function(): ServeOffer.Node
        local is: Joined = { up = false, listener = nil }
        nodes[#nodes + 1] = is
        return node_of(is, if #nodes == 1 then "no answer" else "" end)
      end, tmp, { name = "agent", port = 564, every = Clock.ms(1), say = function(line: string)
        said[#said + 1] = line
      end })
    end)
    local function wait_for(count: integer)
      local deadline = Clock.monotonic_ns() + Clock.seconds(10)
      while #said < count do
        assert(Clock.monotonic_ns() < deadline, table.concat(said, "\n"))
        assert(Clock.sleep(Clock.ms(1)))
      end
    end
    wait_for(2)
    do
      local far <close> = assert(Directory.mount(tmp .. "/far", assert(nodes[2]!.listener).address))
      assert(not far.closed)
      assert(Fs.read(tmp .. "/far") == "for ann@example.com\n")
    end
    assert(nodes[2]!.listener!:close())
    wait_for(4)
    assert(nodes[3]!.up)
    keeper:cancel()
    local _, _ = keeper:join()
    assert(not nodes[3]!.up, "the node stays after the command")
    assert(table.concat(said, "\n") == "not offered, trying again: no answer\noffered at tcp://agent.tail1.ts.net:564\n" ..
        "the node has ended, trying again\noffered at tcp://agent.tail1.ts.net:564")
  end)
end
