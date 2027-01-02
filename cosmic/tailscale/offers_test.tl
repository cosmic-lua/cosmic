--- [`cosmic.tailscale.offers`]: services on a stand-in for a tailnet, which has the addresses of the loopback.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.tailscale.srv")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Offers = require("cosmic.tailscale.offers")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Service = require("cosmic.service")
local Tailscale = require("cosmic.tailscale")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

--- Returns a port that nothing listens at.
local function free_port(): integer
  local one <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  return one.address.port!
end

--- Returns the files of a service: `who` has the name of the caller.
local function greeter(): Service.At
  return function(path: string, user: string): Directory.File?
    if path == "" then return { names = function(): {string} return { "who" } end } end
    return if path == "who" then { read = function(): string return user .. "\n" end } else nil end
  end
end

--- Returns what `who` has for a client that connects to `port` now, or nil and why there is no answer.
local function asked(tmp: string, port: integer): (string) | (nil, Failure)
  local far <close> = assert(Directory.mount(tmp .. "/far", Net.tcp("127.0.0.1", port)))
  assert(not far.closed)
  return Fs.read(tmp .. "/far/who")
end

--- Returns what tailscaled says of the address `address`.
local function whois_body(address: string): string
  return assert(Json.encode({ Node = { ID = 1, StableID = "nMACK", Name = "mack.tail1.ts.net.", User = 1, Addresses = Json.array({ address .. "/32" }),
    Hostinfo = { OS = "linux", Hostname = "mack" } }, UserProfile = { ID = 1, LoginName = "ann@example.com", DisplayName = "Ann" }, CapMap = Json.null }))
end

--- Runs `body` while a stand-in for tailscaled listens at a socket, with the clients of that. `is` says whom it knows and its state.
local function with_daemon(tmp: string, is: {string: string}, body: function(connect: function(): (Tailscale.Client) | (nil, Failure)))
  local socket = tmp .. "/s.sock"
  assert(Server.serve{
    listeners = { Net.unix(socket) },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local _ <close> = Defer.new(function() server:stop() end)
        body(function(): (Tailscale.Client) | (nil, Failure)
          return Tailscale.connect({ socket = socket })
        end)
      end)
    end,
    handle = function(request: Server.Request): Server.Reply
      local what = request.method .. " " .. request.path:gsub("^/localapi/v0/", "")
      if what == "GET status" then
        local mack: Json.Value = { ID = "nMACK", HostName = "mack", DNSName = "mack.tail1.ts.net.", OS = "linux", UserID = 1,
          TailscaleIPs = Json.array({ "127.0.0.1" }), Online = true, Active = false, ExitNode = false, ExitNodeOption = true, Relay = "", CurAddr = "" }
        return { status = 200, body = assert(Json.encode({ Version = "1.106.6", BackendState = is["state"]!, AuthURL = "", Self = mack,
          TailscaleIPs = Json.array({ "127.0.0.1" }), Health = Json.null, MagicDNSSuffix = "tail1.ts.net", Peer = Json.null })) }
      elseif what == "GET whois" then
        if is["knows"] ~= "yes" then return { status = 404, body = "no match for IP:port\n" } end
        return { status = 200, body = whois_body("127.0.0.1") }
      end
      return { status = 200, body = "{}" }
    end,
  })
end

--- `serve` in `ctl` offers a service, which gets the login name of the caller.
local function test_a_service_has_the_login_of_its_caller(tmp: string)
  local is: mut {string: string} = { state = "Running", knows = "yes" }
  with_daemon(tmp, is, function(connect: function(): (Tailscale.Client) | (nil, Failure))
    assert(Fs.mkdirs(tmp .. "/srv"))
    local offers <close> = Offers.new(Offers.daemon(connect), tmp .. "/srv", function(path: string): string
      return if path == "/else/plain" then tmp .. "/srv/plain" else path end
    end)
    local at = tmp .. "/tailnet"
    local _files <close> = assert(Directory.serve(at, Files.tree(Files.daemon(connect), offers)))
    local function says(line: string): string
      local done, why = Fs.write(at .. "/ctl", line)
      return if done ~= nil then "" else tostring(why) end
    end
    local function refuses(line: string, wanted: string)
      local said = says(line)
      assert(said:find(wanted, 1, true) ~= nil, line .. ": " .. said)
    end
    local port, other = free_port(), free_port()
    -- The service starts after it is offered.
    assert(says("serve notes " .. tostring(port)) == "")
    assert(asked(tmp, port) == nil)
    local _notes <close> = assert(Directory.listen(Net.unix(tmp .. "/srv/notes.sock"), greeter()))
    assert(assert(asked(tmp, port)) == "ann@example.com\n")
    assert(assert(Fs.read(at .. "/ctl")) == ("serve notes %d\n"):format(port))
    -- A socket without `.sock`, as a page has them.
    local _plain <close> = assert(Directory.listen(Net.unix(tmp .. "/srv/plain"), greeter()))
    assert(says("serve plain " .. tostring(other)) == "")
    assert(assert(asked(tmp, other)) == "ann@example.com\n")
    refuses("serve plain " .. tostring(port), "in use")
    assert(assert(asked(tmp, other)) == "ann@example.com\n", "a refused port ended the offer")
    assert(says("serve plain") == "")
    -- By its path, from another folder.
    local path = tmp .. "/srv/plain"
    assert(says("serve " .. path .. " " .. tostring(other)) == "")
    assert(assert(asked(tmp, other)) == "ann@example.com\n")
    assert(says("serve " .. path) == "")
    assert(says("serve /else/plain " .. tostring(other)) == "")
    assert(assert(asked(tmp, other)) == "ann@example.com\n")
    assert(says("serve /else/plain") == "")
    assert(asked(tmp, other) == nil)
    -- It moves.
    assert(says("serve notes " .. tostring(other)) == "")
    assert(assert(asked(tmp, other)) == "ann@example.com\n")
    assert(asked(tmp, port) == nil)

    refuses("serve plain", "plain is not offered")
    refuses("serve notes 99999999999999999999", "from 1 to 65535, not 99999999999999999999")
    refuses("serve", "use: serve NAME PORT")
    refuses("serve notes http", "use: serve NAME PORT")
    refuses("serve notes 0", "from 1 to 65535")
    refuses("serve notes 65536", "from 1 to 65535")
    refuses("serve ../notes 80", "no service can have that name")

    is["knows"] = "no"
    assert(asked(tmp, other) == nil, "a caller with no name was served")
    is["knows"] = "yes"
    assert(says("down") == "")
    assert(assert(Fs.read(at .. "/ctl")) == "")
    assert(asked(tmp, other) == nil)
    is["state"] = "Stopped"
    refuses("serve notes " .. tostring(other), "not in a tailnet now")
  end)
end

--- Returns a tailnet where each caller is `ann@example.com`, or is not known if `known` is false. `listens` waits before each listen.
local function network(listens: function(), known: boolean): Offers.Network
  return {
    listen = function(port: integer): ({Net.Acceptor}) | (nil, Failure)
      listens()
      local one, why = Net.listen(Net.tcp("127.0.0.1", port))
      if one == nil then return nil, why end
      return { one }
    end,
    whois = function(address: string): (Tailscale.WhoIs | false) | (nil, Failure)
      if not known then return false end
      return { node = { id = 1, stable_id = "nMACK", name = "mack", host_name = "mack", os = "linux", user_id = 1, addresses = { address }, tags = {} },
        user = { id = 1, login_name = "ann@example.com", display_name = "Ann" }, tagged = false, caps = {}, own = false }
    end,
  }
end

--- A client gets all that the service said before it ended, also if it still writes. An open connection ends with its offer.
local function test_the_last_bytes_and_the_end_of_a_connection(tmp: string)
  Poll.run(function()
    local service <close> = assert(Net.listen(Net.unix(tmp .. "/big.sock")))
    local offers <close> = Offers.new(network(function() end, true), tmp)
    local port = free_port()
    assert(offers:serve("big", port))
    local size = 6000000
    local _ = Poll.spawn(function()
      local there = assert(service:accept())
      assert(there:write(("x"):rep(size)))
      assert(there:close())
    end)
    local near <close> = assert(Net.connect(Net.tcp("127.0.0.1", port)))
    local message = string.pack("<I4Bs2", 9, 100, "")
    local got = 0
    while true do
      -- The client is slower than the service.
      if got < 1000000 then assert(Clock.sleep(Clock.ms(1))) end
      local _, _ = near:write(message)
      local more = near:read()
      if more == nil or more == false then break end
      got = got + #more
    end
    assert(got == size, got)

    local open <close> = assert(Net.connect(Net.tcp("127.0.0.1", port)))
    local there <close> = assert(service:accept())
    assert(offers:stop("big"))
    open:set_timeout(Clock.seconds(10))
    assert(open:read() == false, "the connection outlived its offer")
    assert(there:read() == false, "the service was not told")
  end)
end

--- An offer that waits to listen does not come back after it was ended.
local function test_an_offer_that_ends_before_it_listens(tmp: string)
  Poll.run(function()
    local goes = Poll.notifier()
    local offers <close> = Offers.new(network(function() assert(goes:wait()) end, true), tmp)
    local port = free_port()
    for _, ends in ipairs({ function() offers:close() end, function()
      assert(offers:stop("notes"))
    end }) do
      local why: Failure? = nil
      local asks = Poll.spawn(function()
        local _, refused = offers:serve("notes", port)
        why = refused
      end)
      assert(Clock.sleep(Clock.ms(5)))
      goes:notify_all()
      ends()
      assert(asks:join())
      assert(tostring(why):find("another command changed the offer", 1, true) ~= nil, tostring(why))
      assert(offers:ports()["notes"] == nil)
      assert(Net.connect(Net.tcp("127.0.0.1", port)) == nil, "the port is still open")
    end
    -- The last command wins, also if it asks for what is there.
    local function begins(at: integer): Poll.Task
      local task = Poll.spawn(function() local _, _ = offers:serve("notes", at) end)
      assert(Clock.sleep(Clock.ms(5)))
      return task
    end
    local first = begins(port)
    goes:notify_all()
    assert(first:join())
    local moves = begins(free_port())
    assert(offers:serve("notes", port))
    goes:notify_all()
    assert(moves:join())
    assert(offers:ports()["notes"] == port)
  end)
end

--- An offer ends with its listener.
local function test_the_end_of_an_offer(tmp: string)
  Poll.run(function()
    local made: mut {Net.Listener} = {}
    local _notes <close> = assert(Directory.listen(Net.unix(tmp .. "/notes.sock"), greeter()))
    local offers <close> = Offers.new({
      listen = function(port: integer): ({Net.Acceptor}) | (nil, Failure)
        local one, why = Net.listen(Net.tcp("127.0.0.1", port))
        if one == nil then return nil, why end
        made[#made + 1] = one
        return { one }
      end,
      whois = function(_: string): (Tailscale.WhoIs | false) | (nil, Failure)
        return nil, Failure.new("no map")
      end,
    }, tmp)
    local port = free_port()
    assert(offers:serve("notes", port))
    local conn <close> = assert(Net.connect(Net.tcp("127.0.0.1", port)))
    assert(conn:read() == false, "a caller that could not be looked up was served")
    assert(offers:ports()["notes"] == port)
    assert(made[1]!:close())
    local deadline = Clock.deadline(Clock.seconds(10))
    while offers:ports()["notes"] ~= nil do
      assert(Clock.left(deadline)! > 0, "the offer outlived its listener")
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(offers:serve("notes", port))
  end)
end
