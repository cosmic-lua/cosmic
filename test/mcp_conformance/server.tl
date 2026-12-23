--- The server that the MCP conformance suite tests: every tool, resource and prompt its scenarios name, on
--- [`cosmic.mcp.server`]. [`test/mcp_conformance/run.tl`] runs it.
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Clock = require("cosmic.clock")
local Mcp = require("cosmic.mcp")
local McpServer = require("cosmic.mcp.server")

local IMG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="
local WAV = "UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAAB9AAACABAAZGF0YQIAAAA="
local function b(s: string): string return assert(Codec.unbase64(s)) end

local type Call = McpServer.Call
local type Args = {string: Json.Value}
local function tool(name: string, description: string, call: function(Args, Call): (Mcp.ToolResult) | (nil, Failure),
                    schema?: {string: Json.Value}): McpServer.ToolSpec
  return { tool = { name = name, description = description, inputSchema = schema or Mcp.object_schema({}) }, call = call }
end
local function text_of(e: Mcp.Elicited, field: string): string
  local c = e.content
  local v = if c ~= nil then c[field] else nil end
  if v is string then return v end
  return "?"
end
local function form(field: string, kind?: string): {string: Json.Value}
  return Mcp.object_schema({ [field] = { type = kind or "string" } }, { field })
end

local function failing(): (nil, Failure)
  return nil, Failure.new("This tool intentionally returns an error for testing")
end

local function stateless(): (nil, Failure) return nil, Failure.new("no state") end

local tools: mut {McpServer.ToolSpec} = {
  tool("test_simple_text", "Tests simple text content response", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ "This is a simple text response for testing." })
  end),
  tool("test_image_content", "Tests image content response", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ Mcp.image(b(IMG), "image/png") })
  end),
  tool("test_audio_content", "Tests audio content response", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ Mcp.audio(b(WAV), "audio/wav") })
  end),
  tool("test_embedded_resource", "Tests embedded resource content response", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ Mcp.embedded({ uri = "test://embedded-resource", mimeType = "text/plain",
      text = "This is an embedded resource content." }) })
  end),
  tool("test_multiple_content_types", "Tests response with multiple content types (text, image, resource)",
    function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
      return Mcp.result({ "Multiple content types test:", Mcp.image(b(IMG), "image/png"),
        Mcp.embedded({ uri = "test://mixed-content-resource", mimeType = "application/json", text = '{"test":"data","value":123}' }) })
    end),
  tool("test_tool_with_progress", "Tests tool that reports progress notifications", function(_: Args, call: Call): (Mcp.ToolResult) | (nil, Failure)
    for _, p in ipairs({ 0, 50, 100 }) do
      call.progress(p, 100, "Completed step " .. tostring(p) .. " of 100")
      Clock.sleep(50 * 1000000)!
    end
    return Mcp.result({ "progress done" })
  end),
  tool("test_error_handling", "Tests error response handling", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return failing()
  end),
  tool("json_schema_2020_12_tool", "Tool with JSON Schema 2020-12 features", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ "ok" })
  end, {
    ["$schema"] = "https://json-schema.org/draft/2020-12/schema", type = "object",
    ["$defs"] = { address = { ["$anchor"] = "address", type = "object", properties = { street = { type = "string" }, city = { type = "string" } } } },
    properties = { name = { type = "string" }, address = { ["$ref"] = "#/$defs/address" },
      contactMethod = { type = "string", enum = { "phone", "email" } }, phone = { type = "string" }, email = { type = "string" } },
    allOf = { { anyOf = { { required = { "phone" } }, { required = { "email" } } } } },
    ["if"] = { properties = { contactMethod = { const = "phone" } }, required = { "contactMethod" } },
    ["then"] = { required = { "phone" } }, ["else"] = { required = { "email" } },
    additionalProperties = false }),
  tool("test_input_required_result_elicitation", "MRTR: returns InputRequiredResult with elicitation request",
    function(_: Args, call: Call): (Mcp.ToolResult) | (nil, Failure)
      local got, why = call.elicit("user_name", Mcp.elicit_form("What is your name?", form("name")))
      if got == nil then return nil, why end
      return Mcp.result({ "Hello, " .. text_of(got, "name") .. "!" })
    end),
  tool("test_input_required_result_request_state", "MRTR: returns InputRequiredResult with requestState",
    function(_: Args, call: Call): (Mcp.ToolResult) | (nil, Failure)
      if call.state == nil then call.keep("request-state") end
      local got, why = call.elicit("confirm", Mcp.elicit_form("Please confirm", form("ok", "boolean")))
      if got == nil then return nil, why end
      if call.state ~= "request-state" then return stateless() end
      return Mcp.result({ "state-ok: requestState validated" })
    end),
  tool("test_input_required_result_tampered_state", "MRTR: HMAC-signed requestState integrity test",
    function(_: Args, call: Call): (Mcp.ToolResult) | (nil, Failure)
      if call.state == nil then call.keep("tamper-test") end
      local got, why = call.elicit("confirm", Mcp.elicit_form("Please confirm", form("ok", "boolean")))
      if got == nil then return nil, why end
      return Mcp.result({ "integrity-ok: state verified" })
    end),
  tool("test_input_required_result_multi_round", "MRTR: multi-round InputRequiredResult workflow",
    function(_: Args, call: Call): (Mcp.ToolResult) | (nil, Failure)
      local name = call.state
      if name == nil or name == "" then
        call.keep("")
        local got, why = call.elicit("step1", Mcp.elicit_form("Step 1: What is your name?", form("name")))
        if got == nil then return nil, why end
        name = text_of(got, "name")
        call.keep(name)
      end
      local got, why = call.elicit("step2", Mcp.elicit_form("Step 2: What is your favorite color?", form("color")))
      if got == nil then return nil, why end
      return Mcp.result({ "Multi-round complete for " .. name .. " who likes " .. text_of(got, "color") })
    end),
  tool("test_input_required_result_capabilities", "MRTR: respects client capabilities in inputRequests",
    function(_: Args, call: Call): (Mcp.ToolResult) | (nil, Failure)
      local got, why = call.elicit("elicit_input", Mcp.elicit_form("Elicitation input", form("value")))
      if got == nil then
        if call.capabilities["elicitation"] ~= nil then return nil, why end
        return Mcp.result({ "No supported capabilities declared" })
      end
      return Mcp.result({ "capabilities-ok: received elicit_input" })
    end),
}

local prompts: {McpServer.PromptSpec} = {
  { prompt = { name = "test_simple_prompt", title = "Simple Test Prompt", description = "A simple prompt without arguments" },
    get = function(_: {string: string}, _: Call): (Mcp.PromptResult) | (nil, Failure)
      return { messages = { { role = "user", content = Mcp.text("This is a simple prompt for testing.") } } }
    end },
  { prompt = { name = "test_prompt_with_arguments", title = "Prompt With Arguments", description = "A prompt with required arguments",
    arguments = { { name = "arg1", description = "First test argument", required = true },
      { name = "arg2", description = "Second test argument", required = true } } },
    get = function(a: {string: string}, _: Call): (Mcp.PromptResult) | (nil, Failure)
      return { messages = { { role = "user", content = Mcp.text("Prompt with arguments: arg1='" .. a["arg1"]! .. "', arg2='" .. a["arg2"]! .. "'") } } }
    end },
  { prompt = { name = "test_prompt_with_embedded_resource", title = "Prompt With Embedded Resource",
    description = "A prompt that includes an embedded resource",
    arguments = { { name = "resourceUri", description = "URI of the resource to embed", required = true } } },
    get = function(a: {string: string}, _: Call): (Mcp.PromptResult) | (nil, Failure)
      return { messages = {
        { role = "user", content = Mcp.embedded({ uri = a["resourceUri"]!, mimeType = "text/plain", text = "Embedded resource content for testing." }) },
        { role = "user", content = Mcp.text("Please process the embedded resource above.") } } }
    end },
  { prompt = { name = "test_prompt_with_image", title = "Prompt With Image", description = "A prompt that includes image content" },
    get = function(_: {string: string}, _: Call): (Mcp.PromptResult) | (nil, Failure)
      return { messages = { { role = "user", content = Mcp.image(b(IMG), "image/png") },
        { role = "user", content = Mcp.text("Please analyze the image above.") } } }
    end },
  { prompt = { name = "test_input_required_result_prompt", description = "MRTR: prompt that requires elicitation input" },
    get = function(_: {string: string}, call: Call): (Mcp.PromptResult) | (nil, Failure)
      local got, why = call.elicit("user_context", Mcp.elicit_form("What context should the prompt use?", form("context")))
      if got == nil then return nil, why end
      return { messages = { { role = "user", content = Mcp.text("Prompt with context: " .. text_of(got, "context")) } } }
    end },
}

local server: McpServer.Instance? = nil
local extra: {McpServer.ToolSpec} = {
  tool("test_custom_headers", "Tool with x-mcp-header params", function(a: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ "region " .. tostring(a["region"]) })
  end,
    Mcp.object_schema({ region = { type = "string", ["x-mcp-header"] = "Region" } }, { "region" })),
  tool("test_streaming_elicitation", "Diagnostic tool validating response progress streams", function(_: Args, call: Call): (Mcp.ToolResult) | (nil, Failure)
    call.progress(50, 100)
    return Mcp.result({ "Streaming complete" })
  end),
  tool("test_logging_tool", "Diagnostic logging validator tool", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ "Logging evaluated" })
  end),
  tool("test_trigger_tool_change", "mutates tools", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    server!:update({ tools = tools })
    return Mcp.result({ "Mutation triggered" })
  end),
  tool("test_trigger_prompt_change", "mutates prompts", function(_: Args, _: Call): (Mcp.ToolResult) | (nil, Failure)
    server!:update({ prompts = prompts })
    return Mcp.result({ "Mutation triggered" })
  end),
}
for _, t in ipairs(extra) do
  tools[#tools + 1] = t
end
server = McpServer.new{
  info = { name = "mcp-conformance-test-server", version = "1.0.0" },
  tools = tools,
  resources = {
    { resource = { uri = "test://static-text", name = "static-text", title = "Static Text Resource",
      description = "A static text resource for testing", mimeType = "text/plain" },
      read = function(_: Call): ({Mcp.ResourceContents}) | (nil, Failure)
        return { { uri = "test://static-text", mimeType = "text/plain", text = "This is the content of the static text resource." } }
      end },
    { resource = { uri = "test://static-binary", name = "static-binary", title = "Static Binary Resource",
      description = "A static binary resource (image) for testing", mimeType = "image/png" },
      read = function(_: Call): ({Mcp.ResourceContents}) | (nil, Failure)
        return { { uri = "test://static-binary", mimeType = "image/png", blob = IMG } }
      end },
    { resource = { uri = "test://watched-resource", name = "watched-resource", mimeType = "text/plain" },
      read = function(_: Call): ({Mcp.ResourceContents}) | (nil, Failure)
        return { { uri = "test://watched-resource", mimeType = "text/plain", text = "Watched resource content" } }
      end },
  },
  templates = { { uriTemplate = "test://template/{id}/data", name = "template", title = "Resource Template",
    description = "A resource template with parameter substitution", mimeType = "application/json" } },
  read = function(uri: string, _: Call): ({Mcp.ResourceContents} | false) | (nil, Failure)
    local id = uri:match("^test://template/([^/]+)/data$")
    if id == nil then return false end
    return { { uri = uri, mimeType = "application/json",
      text = assert(Json.encode({ id = id, templateTest = true, data = "Data for ID: " .. id })) } }
  end,
  prompts = prompts,
  complete = function(_: Mcp.Completing, _: Call): (Mcp.Completion) | (nil, Failure)
    return { values = {} }
  end,
  ttl_ns = Clock.seconds(300),
  cache_scope = "public",
}

return function(argv: {string}): integer
  return server:main(argv)
end
