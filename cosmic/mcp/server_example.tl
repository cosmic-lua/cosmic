--- Worked examples for [`cosmic.mcp.server`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local HttpServer = require("cosmic.http.server")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local McpClient = require("cosmic.mcp.client")
local McpServer = require("cosmic.mcp.server")
local Net = require("cosmic.net")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- A server of one tool over HTTP, which lets in a request that holds
--- its token. A call's arguments are held to the tool's schema before its handler runs, and a
--- failure the handler returns goes to the model as a result it can read.
--- A program that serves the client that started it calls
--- `server:serve_stdio()` in place of the handler.
function Example.new()
  local server = McpServer.new{
    info = { name = "divider", version = "1.0.0" },
    tools = { {
      tool = {
        name = "divide",
        description = "Divides one number by another.",
        inputSchema = Mcp.object_schema({ a = { type = "number" }, b = { type = "number" } }, { "a", "b" }),
      },
      call = function(args: {string: Json.Value}, _: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
        local a, b = args["a"], args["b"]
        if not (a is number and b is number) then
          return nil, Failure.new("a and b must be numbers")
        end
        if b == 0 then return nil, Failure.new("b must not be 0") end
        return Mcp.structured({ quotient = a / b })
      end,
    } },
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

--- One message answered with no transport, as a test of a server asks it.
function Example.answer()
  local server = McpServer.new{ info = { name = "empty", version = "1.0.0" } }
  -- A client of an earlier revision opens with `initialize`, which this one refuses.
  local old = server:answer('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}')
  print(old.status, old.body)
  local refusal = assert(Json.object_of(assert(Json.decode_object(assert(old.body)))["error"]))
  assert(old.status == 400 and refusal["code"] == Mcp.UNSUPPORTED_VERSION)
end

return Example
