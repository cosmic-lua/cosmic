--- Worked examples for [`cosmic.mcp.server`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See doc/design.md's `examples` table.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local HttpServer = require("cosmic.http.server")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local McpClient = require("cosmic.mcp.client")
local McpServer = require("cosmic.mcp.server")
local Net = require("cosmic.net")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

local record Divide
  a: number
  --- what to divide by, not 0
  b: number
end

local record Divided
  quotient: number
end

--- Serves one tool over HTTP and accepts requests that carry its token. Record types define the tool's argument and
--- result schemas. Arguments are checked against their schema before the handler runs. If the handler returns a
--- failure, the model receives it as a readable result. A program that serves the client that started it calls
--- `server:serve_stdio()` in place of the handler.
function Example.new()
  local server = McpServer.new{
    info = { name = "divider", version = "1.0.0" },
    tools = { McpServer.structured_tool(Shape.record_of("Divide"), Shape.record_of("Divided"), {
      name = "divide",
      description = "Divides one number by another.",
      call = function(args: Divide, _: McpServer.Call): (Divided) | (nil, Failure)
        if args.b == 0 then return nil, Failure.new("b must not be 0") end
        return { quotient = args.a / args.b }
      end,
    }) },
  }
  -- A real one is made at random and kept out of the program's text.
  local token = "an-example-token-of-no-use"
  local troubles = assert(HttpServer.serving({
    handle = server:handler{ authorize = McpServer.bearer(token) },
  }, function(address: Net.Address)
    local url = "http://127.0.0.1:" .. tostring(address.port) .. "/mcp"
    local session = McpClient.http(url,
      { timeout_ns = Clock.seconds(20), headers = { Authorization = "Bearer " .. token } })
    local half = assert(session:call("divide", { a = 1, b = 2 }))
    print(assert(half.content[1]).text) -- {"quotient":0.5}
    assert(half.isError ~= true and assert(half.content[1]).text == '{"quotient":0.5}')
    local none = assert(session:call("divide", { a = 1, b = 0 }))
    print(none.isError, assert(none.content[1]).text) -- true  b must not be 0
    assert(none.isError == true and assert(none.content[1]).text == "b must not be 0")
    local unfit = assert(session:call("divide", { a = "one", b = 2 }))
    print(unfit.isError, assert(unfit.content[1]).text)
    assert(unfit.isError == true and assert(assert(unfit.content[1]).text):find("inputSchema", 1, true) ~= nil)
    assert(session:close())
    -- A caller with no token is refused.
    local refused, why = McpClient.http(url, { timeout_ns = Clock.seconds(20) }):tools()
    assert(refused == nil and tostring(why):find("401", 1, true) ~= nil)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Handles one message with no transport, as a server test does.
function Example.answer()
  local server = McpServer.new{ info = { name = "empty", version = "1.0.0" } }
  -- A client of an earlier revision opens with `initialize`, which the server refuses.
  local old = server:answer('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}')
  print(old.status, old.body)
  local refusal = assert(Json.object_of(assert(Json.decode_object(assert(old.body)))["error"]))
  assert(old.status == 400 and refusal["code"] == Mcp.UNSUPPORTED_VERSION)
end

return Example
