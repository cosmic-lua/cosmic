--- Worked examples for [`cosmic.mcp.client`]. `cosmic docs` shows each under the symbol it demonstrates, and
--- `cosmic test` runs it like any other test. See doc/design.md's `examples` table. Each example reaches a server on
--- the loopback over HTTP. [`McpClient.spawn`] starts a server as a program and returns the same session.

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

--- Runs `body` with the URL of `server` while it serves. The handler lets in any caller, which suits only a loopback
--- server where every caller may use every tool. [`McpServer.bearer`] asks for a token.
local function serving(server: McpServer.Instance, body: function(url: string))
  local troubles = assert(HttpServer.serving({
    handle = server:handler{ authorize = McpServer.anyone },
  }, function(address: Net.Address)
    body("http://127.0.0.1:" .. tostring(address.port) .. "/mcp")
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Lists what a server offers and reads one of its resources. What the server sends is untrusted input. A request the
--- server refuses fails with its JSON-RPC code.
function Example.http()
  local notes = McpServer.new{
    info = { name = "notes", version = "1.0.0" },
    resources = { {
      resource = { uri = "note://today", name = "today", mimeType = "text/plain" },
      read = function(_: McpServer.Call): ({Mcp.ResourceContents}) | (nil, Failure)
        return { { uri = "note://today", mimeType = "text/plain", text = "buy milk" } }
      end,
    } },
  }
  serving(notes, function(url: string)
    local session = McpClient.http(url, { timeout_ns = Clock.seconds(20) })
    local listed = assert(session:resources())
    assert(#listed == 1)
    for _, resource in ipairs(listed) do
      local contents = assert(session:read(resource.uri))
      print(resource.uri, assert(contents[1]).text) -- note://today  buy milk
      assert(assert(contents[1]).text == "buy milk")
    end
    local none, why = session:read("note://tomorrow")
    print(none, why)
    assert(none == nil and why.code == Mcp.INVALID_PARAMS)
    assert(session:close())
  end)
end

--- A tool that asks the person a question. `elicit` shows the question and returns what the person did. The call is
--- then asked again with their reply. Here a list of replies stands in for the person. The server has only the
--- client's word that a person answered, so a question guards against no caller. A client with no `elicit` fails such
--- a call.
function Example.elicit()
  local notes = McpServer.new{
    info = { name = "notes", version = "1.0.0" },
    tools = { {
      tool = { name = "clear", description = "Deletes every note.", inputSchema = Mcp.object_schema({}) },
      call = function(_: {string: Json.Value}, call: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
        local reply, why = call.elicit("sure", Mcp.elicit_form("Delete every note?",
          Mcp.object_schema({ sure = { type = "boolean" } }, { "sure" })))
        if reply == nil then return nil, why end
        local sure = reply.action == "accept" and (reply.content or {})["sure"] == true
        return Mcp.result({ if sure then "deleted" else "kept" end })
      end,
    } },
  }
  serving(notes, function(url: string)
    local replies: {Mcp.Elicited} = { { action = "decline" }, { action = "accept", content = { sure = true } } }
    local asked = 0
    local session = McpClient.http(url, {
      timeout_ns = Clock.seconds(20),
      elicit = function(question: Mcp.Elicitation): (Mcp.Elicited) | (nil, Failure)
        asked = asked + 1
        print(question.message) -- Delete every note?
        return assert(replies[asked])
      end,
    })
    assert(assert(assert(session:call("clear")).content[1]).text == "kept")
    assert(assert(assert(session:call("clear")).content[1]).text == "deleted")
    assert(asked == 2)
    assert(session:close())
    local mute = McpClient.http(url, { timeout_ns = Clock.seconds(20) })
    local none, why = mute:call("clear")
    print(none, why)
    assert(none == nil and tostring(why):find("cannot be asked for input", 1, true) ~= nil)
  end)
end

return Example
