--- Worked examples for [`cosmic.http.websocket`]. `cosmic docs` shows each example under the symbol it demonstrates,
--- and `cosmic test` runs them like other tests. See the `examples` table in doc/design.md. The server and client
--- share one program on the loopback through [`Server.serving`].

local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local WebSocket = require("cosmic.http.websocket")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- An echo server and its client. The `receive` loop stops on nil (a failed connection) or on the peer's "close"
--- message. A real server listens with [`Server.serve`], and a real client dials a `wss://` URL.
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

--- Subprotocol negotiation: the client offers the protocols it supports, and `protocol` is the one both ends share.
--- When the server's `serve` returns, it closes the socket, and the client receives a "close" with its code.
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
