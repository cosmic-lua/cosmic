--- [`cosmic.tailnet.control`] against a control server written here: it
--- answers `GET /key`, switches `POST /ts2021` to the Noise protocol
--- ([`cosmic.tailnet.noise`]'s server side), sends an early payload and
--- serves HTTP/2 a frame at a time, as Go's control server and headscale
--- do, and checks each request the client sends.
local Clock = require("cosmic.clock")
local Testing = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Control = require("cosmic.tailnet.control")
local ControlMap = require("cosmic.tailnet.control_map")
local H2 = require("cosmic.http.h2")
local Hpack = require("cosmic.http.hpack")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Noise = require("cosmic.tailnet.noise")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local TailKey = require("cosmic.tailnet.key")
local Url = require("cosmic.url")
local Time = require("cosmic.time")
local Tls = require("cosmic.tls")
local Test = require("cosmic.test")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")

Test.policy{ loopback = { "127.0.0.1" } }

local LIMIT <const> = Clock.seconds(20)

--- One request the server read off HTTP/2.
local record Request
  stream: integer
  headers: {string: string}
  body: string
end

--- The server's side of HTTP/2 over a secured stream.
local record Peer
  noise: Noise.Conn
  encoder: Hpack.Encoder
end

local function send(p: Peer, kind: integer, flags: integer, stream: integer, payload: string)
  assert(p.noise:write(H2.frame({ type = kind, flags = flags, stream = stream, payload = payload })))
end

local function respond(p: Peer, stream: integer, status: integer, body?: string, open?: boolean)
  local block = p.encoder:encode({ { name = ":status", value = tostring(status) } })
  local ends = body == nil and open ~= true
  send(p, H2.HEADERS, H2.END_HEADERS | (if ends then H2.END_STREAM else 0 end), stream, block)
  if body ~= nil then
    send(p, H2.DATA, if open == true then 0 else H2.END_STREAM end, stream, body)
  end
end

--- One map message as control frames it: zstd, after its length.
local function message(json: string): string
  local packed = assert(Compress.encode("zstd", json))
  return string.pack("<I4", #packed) .. packed
end

--- Answers `stream` with `status`, header fields `fields` and `body`.
local function respond_with(p: Peer, stream: integer, status: integer, fields: {Hpack.Field}, body: string)
  local all: mut {Hpack.Field} = { { name = ":status", value = tostring(status) } }
  for _, f in ipairs(fields) do
    all[#all + 1] = f
  end
  send(p, H2.HEADERS, H2.END_HEADERS, stream, p.encoder:encode(all))
  send(p, H2.DATA, H2.END_STREAM, stream, body)
end

--- Serves HTTP/2 on `noise` until the client goes, passing each whole
--- request to `handle`.
local function serve_h2(noise: Noise.Conn, handle: function(p: Peer, r: Request))
  local preface = assert(Stream.read_exact(noise, #H2.PREFACE))
  assert(preface == H2.PREFACE)
  local p: Peer = { noise = noise, encoder = Hpack.encoder() }
  local decoder = Hpack.decoder()
  send(p, H2.SETTINGS, 0, 0, "")
  local frames = H2.frames(noise)
  local open: mut {integer: Request} = {}
  local parts: mut {integer: mut {string}} = {}
  while true do
    local f, why = frames:next()
    if f == nil or f == false then
      local _ = why
      break
    end
    if f.type == H2.SETTINGS and (f.flags & H2.ACK) == 0 then
      send(p, H2.SETTINGS, H2.ACK, 0, "")
    elseif f.type == H2.PING and (f.flags & H2.ACK) == 0 then
      send(p, H2.PING, H2.ACK, 0, f.payload)
    elseif f.type == H2.HEADERS then
      assert((f.flags & H2.END_HEADERS) ~= 0)
      local headers: mut {string: string} = {}
      -- A field sent twice is joined, as HTTP joins it.
      for _, field in ipairs(assert(decoder:decode(f.payload))) do
        local had = headers[field.name]
        headers[field.name] = if had ~= nil then had .. ", " .. field.value else field.value end
      end
      open[f.stream] = { stream = f.stream, headers = headers, body = "" }
      parts[f.stream] = {}
      if (f.flags & H2.END_STREAM) ~= 0 then handle(p, open[f.stream]!) end
    elseif f.type == H2.DATA then
      local list = parts[f.stream]!
      list[#list + 1] = f.payload
      if (f.flags & H2.END_STREAM) ~= 0 then
        local r = open[f.stream]!
        handle(p, { stream = r.stream, headers = r.headers, body = table.concat(list) })
      end
    elseif f.type == H2.GOAWAY then
      break
    end
  end
end

--- Serves one HTTP/1.1 connection of the control server: `/key`, or the
--- upgrade to the control protocol, after which `on_noise` has the
--- secured stream.
local function serve_conn(conn: Net.Conn, control: Key.Secret, on_noise: function(noise: Noise.Conn))
  local reader = Message.request_reader()
  local read: Message.RequestRead
  local chunk: string
  repeat
    local got, why = conn:read()
    if got == nil then error(tostring(why)) end
    assert(got ~= false, "the client went before its request")
    chunk = got
    read = reader:feed(chunk)
  until read.status ~= "more"
  local request = assert(read.request, read.reason)
  if request.method == "GET" then
    assert(request.target == "/key?v=152", request.target)
    local body = ('{"legacyPublicKey":"mkey:%s","publicKey":"%s"}'):format(string.rep("0", 64),
      TailKey.public_text("machine", control.public))
    assert(conn:write(assert(Message.format_response({ status = 200, reason = "OK", body = body,
      headers = { ["Content-Type"] = "application/json" } }))))
    return
  end
  assert(request.method == "POST" and request.target == "/ts2021", request.target)
  assert(request.headers["upgrade"] == "tailscale-control-protocol")
  local init = assert(Codec.unbase64(request.headers["x-tailscale-handshake"]!))
  assert(conn:write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: tailscale-control-protocol\r\n" ..
      "Connection: upgrade\r\n\r\n"))
  local noise = Noise.accept(init, Stream.prepend(chunk:sub(read.next), conn), conn, control)
  -- A client that sealed to another key is refused, and the connection closed.
  if noise ~= nil then on_noise(noise) end
end

--- Runs a control server of `control` at a loopback port, serving
--- `connections` connections with `handle` for each HTTP/2 request, and
--- `client` beside it; raises what either raises.
local function with_server(control: Key.Secret, connections: integer, handle: function(p: Peer, r: Request),
                           early: string, client: function(url: string))
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = LIMIT }))
    local server = Poll.spawn(function()
      for _ = 1, connections do
        local conn <close> = assert(listener:accept())
        serve_conn(conn, control, function(noise: Noise.Conn)
          if early ~= "" then
            assert(noise:write("\xff\xff\xffTS" .. string.pack(">I4", #early) .. early))
          end
          serve_h2(noise, handle)
        end)
      end
    end)
    client(("http://127.0.0.1:%d"):format(listener.address.port!))
    assert(server:join(LIMIT))
  end)
end

local function json_of(text: string): {string: Json.Value}
  local value, why = Json.decode(text)
  if value == nil then error(tostring(why)) end
  return assert(Json.object_of(value))
end

local function test_register_and_poll_the_map()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local peer = TailKey.generate()
  local node_text = TailKey.public_text("node", node.public)
  local map_stream = 0
  local seen: mut {string} = {}
  -- The URL's host and port, as Go sends its server URL's.
  local authority = ""
  local self_json = ('{"ID":1,"StableID":"s1","Name":"cosmic.example.ts.net.","User":1,"Key":"%s",' ..
    '"Addresses":["100.64.0.1/32"],"HomeDERP":1}'):format(node_text)
  local handle = function(p: Peer, r: Request)
    local h = r.headers
    assert(h[":method"] == "POST" and h[":scheme"] == "https" and h[":authority"] == authority,
      h[":authority"])
    assert(h["content-type"] == "application/json" and h["ts-lb"] == node_text)
    local body = json_of(r.body)
    assert(body["Version"] == 152 and body["NodeKey"] == node_text)
    local hostinfo = assert(Json.object_of(body["Hostinfo"]))
    assert(hostinfo["Hostname"] == "cosmic" and hostinfo["OS"] == "linux")
    if h[":path"] == "/machine/register" then
      seen[#seen + 1] = "register"
      assert(assert(Json.object_of(body["Auth"]))["AuthKey"] == "tskey-auth-test")
      assert(body["OldNodeKey"] == "nodekey:" .. string.rep("0", 64))
      respond(p, r.stream, 200, '{"User":{"ID":1,"DisplayName":"Test"},"Login":{"LoginName":"test@example.com"},' ..
          '"MachineAuthorized":true}')
    elseif h[":path"] == "/machine/map" and body["Stream"] == true then
      seen[#seen + 1] = "poll"
      assert(body["Compress"] == "zstd" and body["KeepAlive"] == true)
      assert(body["DiscoKey"] == TailKey.public_text("disco", disco.public))
      map_stream = r.stream
      local first = ('{"Node":%s,"Peers":[{"ID":2,"Name":"peer.example.ts.net.","User":1,"Key":"%s",' ..
        '"Addresses":["100.64.0.2/32"],"HomeDERP":2}],"Domain":"example.ts.net",' ..
        '"UserProfiles":[{"ID":1,"LoginName":"test@example.com","DisplayName":"Test"}],' ..
        '"DERPMap":{"Regions":{"1":{"RegionID":1,"RegionCode":"r1","Nodes":[]}}}}'):format(self_json,
          TailKey.public_text("node", peer.public))
      respond(p, r.stream, 200, message(first) .. message('{"KeepAlive":true}'), true)
    elseif h[":path"] == "/machine/map" then
      seen[#seen + 1] = "update"
      assert(body["OmitPeers"] == true and body["Stream"] == nil)
      local endpoints = assert(Json.array_of(body["Endpoints"]))
      assert(endpoints[1] == "192.0.2.7:41641" and Json.array_of(body["EndpointTypes"])![1] == 2)
      respond(p, r.stream, 200, "")
      -- The stream carries the change, then ends.
      local delta = ('{"Node":%s,"PeersRemoved":[2]}'):format(
        (self_json:gsub('"HomeDERP":1', '"HomeDERP":1,"Endpoints":["192.0.2.7:41641"]')))
      send(p, H2.DATA, 0, map_stream, message(delta))
      send(p, H2.DATA, H2.END_STREAM, map_stream, "")
    else
      error("a request of " .. tostring(h[":path"]))
    end
  end
  with_server(control, 2, handle, '{"nodeKeyChallenge":"chalpub:' .. string.rep("ab", 32) .. '"}', function(url: string)
    authority = assert(url:match("^http://(.*)$"))
    local client = assert(Control.connect({ url = url, machine = machine, timeout_ns = LIMIT }))
    assert(client.control_key.bytes == control.public.bytes)
    local reg = assert(client:register({
      node = node, auth_key = "tskey-auth-test", hostname = "cosmic", hostinfo = { OS = "linux" },
    }))
    assert(reg.auth_url == "" and reg.machine_authorized and reg.user_id == 1)
    assert(reg.login_name == "test@example.com" and reg.display_name == "Test")
    local maps: mut {ControlMap.NetMap} = {}
    local updater: Poll.Task? = nil
    assert(client:poll({
      node = node, disco = disco.public, hostname = "cosmic", hostinfo = { OS = "linux" },
      on_netmap = function(netmap: ControlMap.NetMap)
        maps[#maps + 1] = netmap
        if #maps == 1 then
          updater = Poll.spawn(function()
            assert(client:update({
              node = node, disco = disco.public, hostname = "cosmic", hostinfo = { OS = "linux" },
              endpoints = { { addr = "192.0.2.7:41641", type = "stun" } },
            }))
          end)
        end
      end,
    }))
    assert(updater ~= nil)
    assert(updater!:join(LIMIT))
    assert(#maps == 2, tostring(#maps))
    local first, second = maps[1]!, maps[2]!
    assert(first.self.name == "cosmic.example.ts.net." and first.node_key == node.public.bytes)
    assert(first.machine_key == machine.public.bytes)
    assert(#first.peers == 1 and first.peers[1]!.key == peer.public.bytes and first.peers[1]!.home_derp == 2)
    assert(first.domain == "example.ts.net" and first.user_profiles[1]!.login_name == "test@example.com")
    assert(#second.peers == 0 and second.self.endpoints[1] == "192.0.2.7:41641")
    assert(second.derp_map ~= nil)
    assert(client:close())
  end)
  assert(table.concat(seen, ",") == "register,poll,update", table.concat(seen, ","))
end

--- With no auth key, control answers a URL to visit; register again
--- with it as `followup` waits for the person, here answered at once.
local function test_interactive_login_returns_the_url()
  local control, machine, node, old = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local handle = function(p: Peer, r: Request)
    local body = json_of(r.body)
    assert(body["Auth"] == nil)
    -- The old node key's load-balancing header, then the new one's, as Go sends them.
    local lb = TailKey.public_text("node", old.public) .. ", " .. TailKey.public_text("node", node.public)
    assert(r.headers["ts-lb"] == lb, r.headers["ts-lb"])
    assert(body["OldNodeKey"] == TailKey.public_text("node", old.public))
    if body["Followup"] == "" then
      respond(p, r.stream, 200, '{"AuthURL":"https://login.example/a/123"}')
    else
      assert(body["Followup"] == "https://login.example/a/123")
      respond(p, r.stream, 200, '{"MachineAuthorized":true,"User":{"ID":4}}')
    end
  end
  -- No early payload: the HTTP/2 bytes come at once.
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local first = assert(client:register({ node = node, old_node = old.public, hostname = "cosmic" }))
    assert(first.auth_url == "https://login.example/a/123" and not first.machine_authorized)
    local second = assert(client:register({ node = node, old_node = old.public, hostname = "cosmic",
      followup = first.auth_url }))
    assert(second.auth_url == "" and second.machine_authorized and second.user_id == 4)
    assert(client:close())
  end)
end

--- A WebSocket takes the handshake in its URL, offers control's
--- subprotocol, and carries the connection with no HTTP/1.1 before it.
local function test_control_over_a_web_socket()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  local control, machine, node = TailKey.generate(), TailKey.generate(), TailKey.generate()
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = LIMIT }))
    local asked = ""
    local server = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      local text = assert(asked:match("^ws://control%.example:81/ts2021%?X%-Tailscale%-Handshake=(.*)$"), asked)
      local init = assert(Codec.unbase64(assert(Url.unescape(text))))
      serve_h2(assert(Noise.accept(init, conn, conn, control)), function(p: Peer, r: Request)
        respond(p, r.stream, 200, '{"MachineAuthorized":true,"User":{"ID":4}}')
      end)
    end)
    Pages.web_socket = function(url: string, protocols: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
      assert(#protocols == 1 and protocols[1] == "tailscale-control-protocol")
      asked = url
      return Net.connect(listener.address, { timeout_ns = LIMIT })
    end
    local client = assert(Control.connect({ url = "http://control.example:81", machine = machine, control_key = control.public }))
    assert(assert(client:register({ node = node, hostname = "tab" })).machine_authorized)
    assert(client:close())
    assert(server:join(LIMIT))
  end)
end

--- A WebSocket whose server never answers ends at the timeout, as a
--- dialed connection does.
local function test_a_silent_web_socket_times_out()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  local control, machine = TailKey.generate(), TailKey.generate()
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = LIMIT }))
    Pages.web_socket = function(_: string, _: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
      return Net.connect(listener.address)
    end
    local client, why = Control.connect({ url = "http://control.example:81", machine = machine, control_key = control.public,
      timeout_ns = Clock.ms(50) })
    assert(client == nil and why.message:find("timed out", 1, true) ~= nil, tostring(why))
  end)
end

--- A page needs no key given for Tailscale's own server: it goes on to
--- the WebSocket. Only that server could tell that the key is right.
local function test_a_page_has_tailscales_key()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  local asked = ""
  Pages.web_socket = function(url: string, _: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
    asked = url
    return nil, Failure.new("no network here")
  end
  Poll.run(function()
    local client, why = Control.connect({ url = "https://controlplane.tailscale.com", machine = TailKey.generate() })
    assert(client == nil and why.message:find("no network here", 1, true) ~= nil, tostring(why))
    assert(asked:find("wss://controlplane.tailscale.com/ts2021?X-Tailscale-Handshake=", 1, true) == 1, asked)
  end)
end

--- A page's connections take no key by a request of their own, nor a TLS client.
local function test_a_page_needs_the_servers_key()
  local _ <close> = Defer.new(function() Pages.web_socket = nil end)
  local control, machine = TailKey.generate(), TailKey.generate()
  Pages.web_socket = function(_: string, _: {string}, _: integer): (Stream.Duplex) | (nil, Failure)
    error("opened")
  end
  Poll.run(function()
    local none, why = Control.connect({ url = "http://control.example:81", machine = machine })
    assert(none == nil and why.message:find("opts.control_key", 1, true) ~= nil, tostring(why))
    local pinned, refused = Control.connect({ url = "https://control.example", machine = machine, control_key = control.public,
      tls = assert(Tls.client()) })
    assert(pinned == nil and refused.message:find("opts.tls", 1, true) ~= nil, tostring(refused))
  end)
end

local function test_refusals()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local handle = function(p: Peer, r: Request)
    if r.headers[":path"] == "/machine/register" then
      respond(p, r.stream, 200, '{"Error":"invalid auth key"}')
    elseif json_of(r.body)["Stream"] == true then
      respond(p, r.stream, 404, "node not found")
    else
      -- An update whose stream stays open sends nothing: the watchdog
      -- case is the poll's, below.
      respond(p, r.stream, 500, "boom")
    end
  end
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local reg, why = client:register({ node = node, auth_key = "bad", hostname = "x" })
    assert(reg == nil and why.message:find("invalid auth key", 1, true) ~= nil, why!.message)
    assert(why!.code == Control.REFUSED)
    local ok, why2 = client:poll({ node = node, disco = disco.public, hostname = "x",
      on_netmap = function(_: ControlMap.NetMap) error("no map") end })
    assert(ok == nil and why2.message:find("404") ~= nil and why2.message:find("node not found") ~= nil, why2!.message)
    local ok2, why3 = client:update({ node = node, disco = disco.public, hostname = "x" })
    assert(ok2 == nil and why3.message:find("500") ~= nil, why3!.message)
    assert(client:close())
  end)
  -- A server holding another key than the one given refuses the handshake.
  with_server(control, 1, function(_: Peer, _: Request) end, "", function(url: string)
    local client, why = Control.connect({ url = url, machine = machine, control_key = TailKey.generate().public })
    assert(client == nil and why.message:find("no attempt reached the server", 1, true) ~= nil, why!.message)
  end)
end

--- A server that sends GOAWAY but leaves the map poll open takes no more
--- requests: the first it refuses ends the client, and the poll with it.
local function test_a_request_refused_after_goaway_ends_the_client()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local self_json = ('{"Node":{"ID":1,"Key":"%s","Addresses":[]}}'):format(TailKey.public_text("node", node.public))
  local handle = function(p: Peer, r: Request)
    -- A request sent before the GOAWAY was read is not answered.
    if r.headers[":path"] ~= "/machine/map" then return end
    respond(p, r.stream, 200, message(self_json), true)
    send(p, H2.GOAWAY, 0, 0, string.pack(">I4I4", r.stream, H2.NO_ERROR))
  end
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local mapped = Poll.notifier()
    local poll = Poll.spawn(function()
      local _, _ = client:poll({ node = node, disco = disco.public, hostname = "x", compress = true,
        on_netmap = function(_: ControlMap.NetMap)
          mapped:notify_all()
        end })
    end)
    assert(mapped:wait(LIMIT))
    -- The GOAWAY follows the map: a request sent before it is read is
    -- refused by it, and one after is not sent.
    local ok, why = client:set_dns(node.public, "_acme-challenge.wiki.example.ts.net", "TXT", "abc", LIMIT)
    assert(ok == nil and why.code == H2.REFUSED_STREAM, why!.message)
    assert(poll:join(LIMIT), "the map poll outlived the connection's use")
    assert(client:close())
  end)
end

--- A 429, or a 503 with a Retry-After, says how long to wait, as Go's
--- client reads it: delta-seconds or an HTTP date, at most 5 minutes,
--- and 5 to 10 seconds where the header gives no wait it takes. Any
--- other answer, and a 503 with an empty Retry-After, sets no wait.
local function test_a_rate_limited_answer_says_how_long_to_wait()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local date = Time.format_http(Clock.now_ns() + Clock.seconds(60))
  local statuses: {integer} = { 429, 429, 429, 503, 503, 500, 200, 429, 503, 503, 429 }
  local afters: {string} = { "120", "600", "99999", "soon", "", "120", "", date, "7", "", "Fri, 01 Jan 1700 00:00:00 GMT" }
  local next_answer = 0
  local handle = function(p: Peer, r: Request)
    next_answer = next_answer + 1
    local status, after = statuses[next_answer]!, afters[next_answer]!
    if status == 200 then
      respond(p, r.stream, 200, '{"MachineAuthorized":true,"User":{"ID":4}}')
      return
    end
    local fields: {Hpack.Field} = if next_answer ~= 5 then { { name = "retry-after", value = after } } else {} end
    respond_with(p, r.stream, status, fields, "slow down")
  end
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local waits: mut {integer} = {}
    for _ = 1, 8 do
      local _, why = client:register({ node = node, hostname = "x" })
      local wait = if why ~= nil then Control.retry_after(why) else 0 end
      if wait ~= 0 then
        assert(why!.code == 429 or why!.code == 503, tostring(why!.code))
        assert(why!.message:find("rate limited: ask again in", 1, true) ~= nil, why!.message)
      end
      waits[#waits + 1] = wait
    end
    assert(waits[1] == Clock.seconds(120) and waits[2] == Clock.seconds(300), tostring(waits[2]))
    for _, i in ipairs({ 3, 4 }) do
      assert(waits[i]! >= Clock.seconds(5) and waits[i]! < Clock.seconds(10), tostring(waits[i]))
    end
    assert(waits[5] == 0 and waits[6] == 0 and waits[7] == 0)
    assert(waits[8]! > Clock.seconds(50) and waits[8]! <= Clock.seconds(60), tostring(waits[8]))
    -- The map poll and the update read it too; an empty field is none.
    local ok, why = client:poll({ node = node, disco = disco.public, hostname = "x",
      on_netmap = function(_: ControlMap.NetMap) error("no map") end })
    assert(ok == nil and why.code == 503 and Control.retry_after(why) == Clock.seconds(7), why!.message)
    local ok2, why2 = client:update({ node = node, disco = disco.public, hostname = "x" })
    assert(ok2 == nil and why2.code == 503 and Control.retry_after(why2) == 0, why2!.message)
    -- The time since a date of 1700 is more nanoseconds than an integer holds.
    local ok3, why3 = client:update({ node = node, disco = disco.public, hostname = "x" })
    assert(ok3 == nil and Control.retry_after(why3) >= Clock.seconds(5), why3!.message)
    assert(client:close())
  end)
end

--- set-dns posts the record for the node, as Go's SetDNSRequest, and
--- a refusal says control's words.
local function test_set_dns_asks_control_for_the_record()
  local control, machine, node = TailKey.generate(), TailKey.generate(), TailKey.generate()
  local node_text = TailKey.public_text("node", node.public)
  local seen: mut {string} = {}
  local handle = function(p: Peer, r: Request)
    assert(r.headers[":path"] == "/machine/set-dns" and r.headers["ts-lb"] == node_text)
    local body = json_of(r.body)
    assert(body["Version"] == 152 and body["NodeKey"] == node_text and body["Type"] == "TXT")
    local line = tostring(body["Name"]) .. "=" .. tostring(body["Value"])
    seen[#seen + 1] = line
    if body["Name"] == "_acme-challenge.wiki.example.ts.net" then
      respond(p, r.stream, 200, "{}")
    else
      respond(p, r.stream, 403, "not your name\n")
    end
  end
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    assert(client:set_dns(node.public, "_acme-challenge.wiki.example.ts.net", "TXT", "abc", LIMIT))
    local ok, why = client:set_dns(node.public, "_acme-challenge.other.example.ts.net", "TXT", "def", LIMIT)
    assert(ok == nil and why.message:find("set-dns answered 403", 1, true) ~= nil and
        why.message:find("not your name", 1, true) ~= nil, why!.message)
    assert(client:close())
  end)
  assert(table.concat(seen, ",") == "_acme-challenge.wiki.example.ts.net=abc,_acme-challenge.other.example.ts.net=def",
    table.concat(seen, ","))
end

--- A map message that is no JSON object fails the poll.
local function test_a_map_message_that_does_not_read_fails_the_poll()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  for _, text in ipairs({ "[]", "not json" }) do
    with_server(control, 1, function(p: Peer, r: Request)
      respond(p, r.stream, 200, message(text), true)
    end, "", function(url: string)
      local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
      local ok, why = client:poll({ node = node, disco = disco.public, hostname = "x", watchdog_ns = LIMIT,
        on_netmap = function(_: ControlMap.NetMap) error("no map") end })
      assert(ok == nil and why.message:find("a map message is not a JSON object", 1, true) ~= nil, tostring(why))
      assert(client:close())
    end)
  end
end

--- A map stream that goes quiet past the watchdog fails, as Go's does.
local function test_a_quiet_map_stream_trips_the_watchdog()
  local _time <close> = Testing.hold()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local self_json = ('{"Node":{"ID":1,"Key":"%s","Addresses":[]}}'):format(TailKey.public_text("node", node.public))
  local handle = function(p: Peer, r: Request)
    respond(p, r.stream, 200, message(self_json), true)
  end
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local maps = 0
    local started = Clock.monotonic_ns()
    local ok, why = client:poll({ node = node, disco = disco.public, hostname = "x", compress = true,
      watchdog_ns = Clock.ms(300), on_netmap = function(_: ControlMap.NetMap)
        maps = maps + 1
      end })
    assert(ok == nil and why!.message:find("no map message came") ~= nil, why!.message)
    assert(maps == 1 and Clock.monotonic_ns() - started == Clock.ms(300))
    assert(client:close())
  end)
  -- Closing the client from `on_netmap` ends the poll as asked, not as a failure.
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local ok, why = client:poll({ node = node, disco = disco.public, hostname = "x", compress = true,
      watchdog_ns = LIMIT, on_netmap = function(_: ControlMap.NetMap)
        local _, _ = client:close()
      end })
    assert(ok == true, why and why.message)
  end)
end

--- An upgrade refused, or answered with a 101 to another protocol, fails
--- and closes the connection.
local function test_an_upgrade_is_to_the_control_protocol()
  local machine, control = Key.generate("x25519"), Key.generate("x25519")
  local function refusal(response: string): string
    local said: mut {string} = {}
    Poll.run(function()
      local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = LIMIT }))
      local server = Poll.spawn(function()
        local conn <close> = assert(listener:accept())
        assert((conn:read()) ~= nil)
        assert(conn:write(response .. "\r\n\r\n"))
        assert(conn:read() == false, "the client left its connection open")
      end)
      local client, why = Control.connect({
        url = ("http://127.0.0.1:%d"):format(listener.address.port!), machine = machine, control_key = control.public,
      })
      assert(client == nil)
      said[1] = tostring(why)
      assert(server:join(LIMIT))
    end)
    return said[1]!
  end
  local other = refusal("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket")
  assert(other:find('switched to "websocket", not tailscale-control-protocol', 1, true) ~= nil, other)
  local none = refusal("HTTP/1.1 101 Switching Protocols")
  assert(none:find('switched to "", not', 1, true) ~= nil, none)
  local forbidden = refusal("HTTP/1.1 403 Forbidden\r\nContent-Length: 0")
  assert(forbidden:find("answered 403 Forbidden, not 101", 1, true) ~= nil, forbidden)
end

--- A server key of low order fails the connect, rather than raise.
local function test_a_server_key_of_low_order_is_refused()
  local control, machine = TailKey.generate(), TailKey.generate()
  -- A server is there to reach, but the client goes no further than the key.
  with_server(control, 0, function(_: Peer, _: Request) end, "", function(url: string)
    local zero = assert(Key.public("x25519", string.rep("\0", 32)))
    local client, why = Control.connect({ url = url, machine = machine, control_key = zero })
    assert(client == nil and why.message:find("low order", 1, true) ~= nil, why!.message)
  end)
end

--- The Noise key of an `https` URL is fetched over TLS alone: never in
--- the clear at port 80, where anyone on the path could answer their own.
local function test_the_server_key_is_never_fetched_in_the_clear()
  Poll.run(function()
    local key, why = Control.server_key({ url = "https://127.0.0.1", machine = TailKey.generate(),
      timeout_ns = Clock.seconds(2) })
    assert(key == nil, "a key from nowhere")
    assert(why.message:find("over https at port 443", 1, true) ~= nil, why.message)
    assert(why.message:find("port 80", 1, true) == nil and why.message:find("http:", 1, true) == nil, why.message)
  end)
end

--- An `https` URL tries port 443 alone: port 80 in the clear, which
--- drops the post-quantum TLS around Noise, only where asked.
local function test_an_https_url_never_upgrades_in_the_clear_unless_asked()
  Poll.run(function()
    local opts: Control.Options = { url = "https://127.0.0.1", machine = TailKey.generate(),
      control_key = TailKey.generate().public, timeout_ns = Clock.seconds(2) }
    local client, why = Control.connect(opts)
    assert(client == nil and why!.message:find("(https: ", 1, true) ~= nil, why!.message)
    assert(why!.message:find("http:", 1, true) == nil, why!.message)
    local fallen, why2 = Control.connect({ url = opts.url, machine = opts.machine, control_key = opts.control_key,
      timeout_ns = opts.timeout_ns, cleartext_fallback = true })
    assert(fallen == nil and why2!.message:find("; http: ", 1, true) ~= nil, why2!.message)
  end)
end

--- An `http` URL to a host that is not loopback would fetch the key in
--- the clear: it is refused before any dial, by server_key and connect.
local function test_an_http_url_off_loopback_needs_a_given_key()
  Poll.run(function()
    for _, url in ipairs({ "http://192.0.2.1", "http://control.test:8080", "http://[2001:db8::1]" }) do
      local opts: Control.Options = { url = url, machine = TailKey.generate(), timeout_ns = Clock.seconds(2) }
      local key, why = Control.server_key(opts)
      assert(key == nil and why!.message:find("control_key", 1, true) ~= nil, why!.message)
      local client, why2 = Control.connect(opts)
      assert(client == nil and why2!.message:find("control_key", 1, true) ~= nil, why2!.message)
    end
  end)
end

--- A server that answers PINGs but never the map request fails the poll
--- in the watchdog's time, as Go's watchdog covers the request too.
local function test_an_unanswered_map_request_trips_the_watchdog()
  local _time <close> = Testing.hold()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  with_server(control, 1, function(_: Peer, _: Request) end, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local result = ""
    local started = Clock.monotonic_ns()
    local poller = Poll.spawn(function()
      local ok, why = client:poll({ node = node, disco = disco.public, hostname = "x", watchdog_ns = Clock.ms(300),
        on_netmap = function(_: ControlMap.NetMap) error("no map") end })
      result = if ok == nil then why.message else "true" end
    end)
    assert(poller:join(LIMIT), "the poll did not end")
    assert(Clock.monotonic_ns() - started == Clock.ms(300), "the poll did not end at the watchdog's time")
    assert(result:find("did not answer the map request", 1, true) ~= nil, result)
    assert(client:close())
  end)
end

--- Control asks the node by HTTP (c2n): a map message's PingRequest of
--- type `c2n` carries an HTTP/1 request, and the node posts its answer,
--- an HTTP/1 response, to the request's URL. A repeat of the last URL
--- is ignored, as is a ping of another type or a payload that is no
--- request; a handler that raises, or returns parts that do not format,
--- answers 500; and closing the client ends a handler still running.
local function test_c2n_requests_are_answered()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local self_json = ('{"Node":{"ID":1,"Key":"%s","Addresses":["100.64.0.1/32"]}}'):format(
    TailKey.public_text("node", node.public))
  local function ping(url: string, request: string, kind?: string): string
    return ('{"PingRequest":{"URL":"%s","Types":"%s","Payload":"%s"}}'):format(url, kind or "c2n",
      Codec.base64(request))
  end
  local asked = "GET /vip-services HTTP/1.1\r\nHost: node\r\n\r\n"
  local answers: mut {string: string} = {}
  local map_stream = 0
  local handle = function(p: Peer, r: Request)
    local path = r.headers[":path"]!
    if path == "/machine/map" then
      map_stream = r.stream
      respond(p, r.stream, 200, message(self_json) .. message(ping("https://unused/c2n/one?x=1", asked)) ..
          message(ping("https://unused/c2n/one?x=1", asked)) ..
          message(ping("https://unused/c2n/disco", asked, "disco")) ..
          message('{"PingRequest":{"URL":"https://unused/c2n/junk","Types":"c2n","Payload":"!!"}}') ..
          message(ping("https://unused/c2n/garbled", "not a request\r\n\r\n")) ..
          message(ping("https://unused/c2n/hang", "GET /hang HTTP/1.1\r\n\r\n")) ..
          message(ping("https://unused/c2n/bad", "GET /bad HTTP/1.1\r\n\r\n")) ..
          message(ping("https://unused/c2n/two", "POST /boom HTTP/1.1\r\nContent-Length: 2\r\n\r\nhi")), true)
    else
      assert(answers[path] == nil, "answered twice: " .. path)
      answers[path] = r.body
      respond(p, r.stream, 200, "")
      if answers["/c2n/one?x=1"] ~= nil and answers["/c2n/two"] ~= nil and answers["/c2n/bad"] ~= nil then
        send(p, H2.DATA, H2.END_STREAM, map_stream, "")
      end
    end
  end
  local started = Clock.monotonic_ns()
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    local seen: mut {string} = {}
    local ok, why = client:poll({ node = node, disco = disco.public, hostname = "x", watchdog_ns = LIMIT,
      on_netmap = function(_: ControlMap.NetMap) end,
      on_c2n = function(request: Message.Request): Message.ResponseParts
        seen[#seen + 1] = request.method .. " " .. request.target .. " " .. request.body
        if request.target == "/boom" then error("boom") end
        if request.target == "/hang" then
          local _, _ = Clock.sleep(LIMIT * 10)
        end
        if request.target == "/bad" then return { status = 42 } end
        return { status = 200, headers = { ["Content-Type"] = "application/json" }, body = '{"ok":true}' }
      end })
    assert(ok == true, why and why.message)
    assert(table.concat(seen, ",") == "GET /vip-services ,GET /hang ,GET /bad ,POST /boom hi", table.concat(seen, ","))
    assert(answers["/c2n/hang"] == nil and answers["/c2n/disco"] == nil and answers["/c2n/junk"] == nil)
    assert(answers["/c2n/garbled"] == nil)
    local reader = Message.response_reader()
    local read = reader:feed(answers["/c2n/one?x=1"]!)
    local response = assert(read.response, read.reason)
    assert(response.status == 200 and response.body == '{"ok":true}', response.body)
    assert(response.headers["content-type"] == "application/json")
    for _, path in ipairs({ "/c2n/two", "/c2n/bad" }) do
      local failed = assert(Message.response_reader():feed(answers[path]!).response)
      assert(failed.status == 500, tostring(failed.status))
    end
    -- The handler still asleep is ended with the client, so the run ends.
    assert(client:close())
  end)
  assert(Clock.monotonic_ns() - started < LIMIT)
end

--- A to-be-closed value that tells `notifier` its scope ended.
local class Ended
  notifier: Poll.Notifier

  function __close(self)
    self.notifier:notify_all()
  end
end

--- A c2n handler past its limit is ended, its `<close>` run, and control
--- gets no answer to its request.
local function test_a_c2n_handler_past_its_limit_is_ended()
  local control, machine, node, disco = TailKey.generate(), TailKey.generate(), TailKey.generate(), TailKey.generate()
  local self_json = ('{"Node":{"ID":1,"Key":"%s","Addresses":["100.64.0.1/32"]}}'):format(
    TailKey.public_text("node", node.public))
  local function ping(path: string): string
    return message(('{"PingRequest":{"URL":"https://unused%s","Types":"c2n","Payload":"%s"}}'):format(path,
      Codec.base64("GET " .. path .. " HTTP/1.1\r\n\r\n")))
  end
  local posted: mut {string} = {}
  local handle = function(p: Peer, r: Request)
    local path = r.headers[":path"]!
    if path ~= "/machine/map" then posted[#posted + 1] = path end
    respond(p, r.stream, 200, if path == "/machine/map" then message(self_json) .. ping("/hang") else "" end,
      path == "/machine/map")
  end
  with_server(control, 1, handle, "", function(url: string)
    local client = assert(Control.connect({ url = url, machine = machine, control_key = control.public }))
    Test.raises(function()
      local _, _ = client:poll({ node = node, disco = disco.public, hostname = "x", c2n_timeout_ns = -1,
        on_netmap = function(_: ControlMap.NetMap) end })
    end, "c2n_timeout_ns")
    local ended = Poll.notifier()
    local closer = Poll.spawn(function()
      assert(ended:wait(Clock.seconds(5)), "the handler was not ended")
      -- Time for an answer, which would be wrong, to be posted.
      assert(Clock.sleep(Clock.ms(300)))
      assert(client:close())
    end)
    local ok, why = client:poll({ node = node, disco = disco.public, hostname = "x", watchdog_ns = LIMIT,
      c2n_timeout_ns = Clock.ms(100), on_netmap = function(_: ControlMap.NetMap) end,
      on_c2n = function(_: Message.Request): Message.ResponseParts
        local _ <close>: Ended = { notifier = ended }
        local _, _ = Clock.sleep(LIMIT * 10)
        return { status = 200 }
      end })
    assert(ok == true, why and why.message)
    assert(closer:join(LIMIT))
  end)
  assert(#posted == 0, table.concat(posted, ","))
end
