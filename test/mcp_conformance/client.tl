--- What the client side of the MCP conformance suite runs, one process a scenario: a session of [`McpClient.http`] at the
--- URL that is the last argument, which does what the scenario of `MCP_CONFORMANCE_SCENARIO` waits for. The suite's mock
--- servers judge the requests, and this exits 1 where a call the scenario needs failed.
---
--- [`test/mcp_conformance/run.tl`] runs it.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local McpOAuth = require("cosmic.mcp.oauth")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local McpClient = require("cosmic.mcp.client")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")

local function say(t: string) local _, _ = Fs.put(Fs.stderr, t .. "\n") end

--- The first authorization server that the endpoint `url` names.
local function issuer_of(url: string): string
  local at = url:gsub("/mcp$", "") .. "/.well-known/oauth-protected-resource"
  for _, each in ipairs({ at .. "/mcp", at }) do
    local got = Oauth.document(each, { timeout_ns = Clock.seconds(10) })
    local object = if got ~= nil then got.object else nil end
    local servers = if object ~= nil then Json.array_of(object["authorization_servers"]) else nil end
    if servers ~= nil then return tostring(servers[1]) end
  end
  return "none"
end

--- The id and the secret of a client registered at `issuer`, as a person would before giving them to the client: cosmic's
--- own does not register itself.
local function registered(issuer: string): (string, string)
  local found = Oauth.document(issuer .. "/.well-known/oauth-authorization-server", { timeout_ns = Clock.seconds(10) })!
  local at = assert(Json.string_of(assert(found.object)["registration_endpoint"]))
  local got = Http.request("POST", at, {
    timeout_ns = Clock.seconds(10), headers = { ["Content-Type"] = "application/json" },
    body = assert(Json.encode({ client_name = "cosmic", application_type = "native", redirect_uris = { "http://127.0.0.1/callback" } })) })!
  local given = Json.decode_object(got.body)!
  return assert(Json.string_of(given["client_id"])), assert(Json.string_of(given["client_secret"]))
end

return function(argv: {string}): integer
  local url = argv[#argv]!
  local scenario = Env.get("MCP_CONFORMANCE_SCENARIO") or ""
  local code = 0
  Poll.run(function()
    local oauth: McpOAuth.Options? = nil
    if scenario:find("^auth/") ~= nil then
      local context = assert(Json.decode_object(Env.get("MCP_CONFORMANCE_CONTEXT") or "{}"))
      local id, secret = Json.string_of(context["client_id"]), Json.string_of(context["client_secret"])
      if scenario == "auth/token-endpoint-auth-basic" or scenario == "auth/token-endpoint-auth-post" then
        id, secret = registered(issuer_of(url))
      end
      oauth = {
        -- The document's URL goes to the server that says it takes one; the others are taken to have this client registered.
        client_id = id or (if scenario == "auth/basic-cimd" then "https://conformance-test.local/client-metadata.json" else "cosmic" end),
        client_secret = secret,
        issuer = if secret ~= nil then issuer_of(url) else nil end,
        open = function(u: string): (true) | (nil, Failure)
          Poll.spawn(function()
            local _, why = Http.get(u, { timeout_ns = Clock.seconds(10) })
            if why ~= nil then say("open: " .. tostring(why)) end
          end)
          return true
        end,
      }
    end
    local opts: McpClient.HttpOptions = {
      oauth = oauth,
      timeout_ns = Clock.seconds(20),
      info = { name = "cosmic-conformance", version = "1" },
      elicit = function(_: Mcp.Elicitation): (Mcp.Elicited) | (nil, Failure)
        return { action = "accept", content = { name = "cosmic", ok = true, color = "blue", context = "c", value = "v" } }
      end,
    }
    local s = McpClient.http(url, opts)
    local tools, why = s:tools()
    if tools == nil then
      say("tools: " .. tostring(why))
      code = 1
      return
    end
    say("tools: " .. tostring(#tools))
    local calls: mut {{string: Json.Value}} = {}
    local raw = Env.get("MCP_CONFORMANCE_CONTEXT")
    if raw ~= nil then
      local ctx = Json.decode_object(raw)
      if ctx ~= nil then
        for _, c in ipairs(Json.array_of(ctx["toolCalls"]) or {}) do
          local o = Json.to_object(c)
          if o ~= nil then calls[#calls + 1] = o end
        end
      end
    end
    if scenario == "sep-2322-client-request-state" then
      local t = Poll.spawn(function()
        local got, w = s:call("test_mrtr_echo_state", {})
        say("echo: " .. tostring(got ~= nil) .. " " .. tostring(w))
      end)
      local _, _ = s:call("test_mrtr_unrelated", {})
      local _, _ = t:join()
      for _, n in ipairs({ "test_mrtr_no_state", "test_mrtr_no_result_type" }) do
        local got, w = s:call(n, {})
        say(n .. ": " .. tostring(got ~= nil) .. " " .. tostring(w))
      end
    elseif #calls > 0 then
      for _, c in ipairs(calls) do
        local got, w = s:call(tostring(c["name"]), assert(Json.to_object(c["arguments"])))
        say(tostring(c["name"]) .. ": " .. tostring(got ~= nil) .. " " .. tostring(w))
      end
    else
      local pick: Mcp.Tool? = nil
      for _, t in ipairs(tools) do
        if t.name == "test-tool" then pick = t end
      end
      pick = pick or tools[1]
      local listed = pick
      for _, t in ipairs(tools) do
        -- Told the schema that the other tool was listed with, to see that no keyword of it was lost.
        if t.name == "json_schema_echo" and listed ~= nil then
          local _, _ = s:call(t.name, { schema = listed.inputSchema })
        end
      end
      if pick ~= nil and scenario ~= "json-schema-ref-no-deref" then
        local args: {string: Json.Value} = {}
        if scenario == "tools_call" then args = { a = 2, b = 3 } end
        local got, cwhy = s:call(pick.name, args)
        if got == nil then
          say("call: " .. tostring(cwhy))
          code = 1
        end
      end
    end
    local _, _ = s:close()
  end)
  return code
end
