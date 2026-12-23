--- Worked examples for [`cosmic.http.websocket`], shown by `cosmic docs`
--- under the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table. The server and the
--- client share one program here, on the loopback, through [`Server.serving`].

local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local WebSocket = require("cosmic.http.websocket")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- A server that sends each message back, and a client of it. A loop on
--- `receive` ends at nil, a connection that failed, or at the peer's "close".
--- A real server listens with [`Server.serve`], and a real client dials a
--- `wss://` URL.
function Example.accept()
  local function handle(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      while true do
        local message = ws:receive()
        if message == nil or message.kind == "close" then return end
        assert(ws:send(message.data, message.kind))
      end
    end)
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local ws = assert(WebSocket.connect("ws://127.0.0.1:" .. tostring(address.port) .. "/echo"))
    assert(ws:send("hello"))
    local reply = assert(ws:receive())
    print(reply.kind, reply.data) -- text  hello
    assert(reply.kind == "text" and reply.data == "hello")
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A subprotocol agreed on: the client offers those it speaks, and `protocol`
--- is the one both ends have. A server whose `serve` returns closes the
--- socket, which the client receives as a "close" with its code.
function Example.protocols()
  local function handle(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      assert(ws:send("speaking " .. ws.protocol))
    end, { protocols = { "chat.v2", "chat.v1" } })
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local ws = assert(WebSocket.connect("ws://127.0.0.1:" .. tostring(address.port) .. "/", { protocols = { "chat.v1" } }))
    local said = assert(ws:receive())
    local last = assert(ws:receive())
    print(ws.protocol, said.data, last.kind, last.code) -- chat.v1  speaking chat.v1  close  1000
    assert(ws.protocol == "chat.v1" and said.data == "speaking chat.v1")
    assert(last.kind == "close" and last.code == 1000)
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

return Example
