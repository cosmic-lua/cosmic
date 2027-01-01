--- [`cmd.cosmic.agent_serve`]: the offer, on a stand-in for a tailnet.

local AgentServe = require("cmd.cosmic.agent_serve")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Offers = require("cosmic.tailscale.offers")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Tailscale = require("cosmic.tailscale")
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
          AgentServe.keep(connect, offers, { name = "claude", port = port, every = Clock.ms(1),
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
