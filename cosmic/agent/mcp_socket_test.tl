--- An MCP server of cosmic agent's config that runs already, reached at its unix socket.
local AgentMcp = require("cosmic.agent.mcp")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local McpServer = require("cosmic.mcp.server")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")

--- A network namespace of the test's own, which a unix socket needs.
Test.policy{ loopback = { "127.0.0.1" } }

local record Step
  by: integer
end

local record Place
  at: integer
end

--- A program that runs already, reached at its socket: its tools are listed and called over one connection, a server that
--- closed it is connected to again, and one whose socket the tools could have put there is not.
local function test_a_running_program_is_reached_at_its_socket(tmp: string)
  local home, work = tmp .. "/run", tmp .. "/work"
  assert(Fs.mkdirs(home))
  assert(Fs.mkdirs(work))
  local count = 0
  local server = McpServer.new{ info = { name = "player", version = "1" }, tools = {
    McpServer.structured_tool(Shape.record_of("Step"), Shape.record_of("Place"), {
      name = "step", description = "Moves on.",
      call = function(args: Step, _: McpServer.Call): (Place) | (nil, Failure)
        count = count + args.by
        return { at = count }
      end }),
    McpServer.structured_tool(Shape.record_of("Step"), Shape.record_of("Place"), {
      name = "where", description = "Says where it is.", annotations = { readOnlyHint = true, openWorldHint = false },
      call = function(_: Step, _: McpServer.Call): (Place) | (nil, Failure)
        return { at = count }
      end }),
    McpServer.structured_tool(Shape.record_of("Step"), Shape.record_of("Place"), {
      name = "fetch", description = "Reads a page.", annotations = { readOnlyHint = true },
      call = function(_: Step, _: McpServer.Call): (Place) | (nil, Failure)
        return { at = count }
      end }) } }
  local config = Json.encode({ servers = { player = { socket = home .. "/p.sock" }, planted = { socket = work .. "/p.sock" } } })
  assert(Fs.write(tmp .. "/mcp.json", assert(config)))
  local set = AgentMcp.new(assert(AgentMcp.load(tmp .. "/mcp.json")), work)
  local listed, _ = Json.encode(AgentMcp.listed(set))
  assert(listed == '[{"name":"planted","reached":"socket"},{"name":"player","reached":"socket"}]', listed)
  Poll.run(function()
    local none, why = AgentMcp.tools(set, "player")
    assert(none == nil and tostring(why):find("the MCP server player", 1, true) ~= nil, tostring(why))
    local listener <close> = assert(Net.listen(Net.unix(home .. "/p.sock")))
    local accepted: mut {Net.Conn} = {}
    local serving = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        accepted[#accepted + 1] = conn
        Poll.spawn(function() local _, _ = server:serve_stdio(conn, conn) end)
      end
    end)
    assert(#assert(AgentMcp.tools(set, "player")) == 3)
    -- Which tool only reads is the server's own word; one that says nothing, is not there, or cannot be asked does not.
    assert(AgentMcp.only_reads(set, "player", "where") and not AgentMcp.only_reads(set, "player", "step") and
        not AgentMcp.only_reads(set, "player", "none") and not AgentMcp.only_reads(set, "player", "fetch") and not AgentMcp.only_reads(set, "planted", "where"))
    for want = 1, 2 do
      local gave = assert(AgentMcp.call(set, "player", "step", { by = 1 }))
      assert(assert(Json.object_of(gave["structuredContent"]))["at"] == want)
    end
    assert(#accepted == 1, "one connection serves the session")
    assert(accepted[1]!:close())
    local lost, lost_why = AgentMcp.call(set, "player", "step", { by = 1 })
    assert(lost == nil and tostring(lost_why):find("player.step", 1, true) ~= nil, tostring(lost_why))
    assert(AgentMcp.call(set, "player", "step", { by = 1 }))
    assert(#accepted == 2)
    local refused, refused_why = AgentMcp.tools(set, "planted")
    assert(refused == nil and tostring(refused_why):find("which the tools may write", 1, true) ~= nil, tostring(refused_why))
    AgentMcp.close(set)
    serving:cancel()
  end)
end
