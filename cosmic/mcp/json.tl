--- The JSON the protocol sends each record of [`cosmic.mcp`] as: a tool as `tools/list` lists it, a tool's result as
--- the server sends it for `tools/call` (a result's fields), and the rest, each a [`Json.Value`] for [`Json.encode`]. A program that
--- prints or keeps what a server sent writes it with these, as `cosmic mcp` does; [`cosmic.mcp.server`] sends the
--- same.
---
---     local tools = assert(session:tools())
---     print(assert(Json.encode(McpJson.list(tools, McpJson.tool))))
--- @public
--- @computes

local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")

local record McpJson
end

--- Sets `key` of `o` to `v`, where `v` is there.
local function put(o: mut {string: Json.Value}, key: string, v: Json.Value?)
  if v ~= nil then o[key] = v end
end

--- `list` as a JSON array of strings.
function McpJson.strings(list: {string}): Json.Value
  local out: mut {Json.Value} = {}
  for i, s in ipairs(list) do
    out[i] = s
  end
  return Json.array(out)
end

local strings = McpJson.strings

local function icons(list?: {Mcp.Icon}): Json.Value?
  if list == nil then return nil end
  local out: mut {Json.Value} = {}
  for _, icon in ipairs(list) do
    local o: mut {string: Json.Value} = { src = icon.src }
    put(o, "mimeType", icon.mimeType)
    if icon.sizes ~= nil then o["sizes"] = strings(icon.sizes) end
    put(o, "theme", icon.theme)
    out[#out + 1] = o
  end
  return Json.array(out)
end

local function annotations(a?: Mcp.Annotations): Json.Value?
  if a == nil then return nil end
  local o: mut {string: Json.Value} = {}
  if a.audience ~= nil then
    local roles: mut {string} = {}
    for i, role in ipairs(a.audience) do
      roles[i] = role
    end
    put(o, "audience", strings(roles))
  end
  put(o, "priority", a.priority)
  put(o, "lastModified", a.lastModified)
  return o
end

--- `info`, a client's or a server's, as the protocol sends it.
function McpJson.implementation(info: Mcp.Implementation): Json.Value
  local o: mut {string: Json.Value} = { name = info.name, version = info.version }
  put(o, "title", info.title)
  put(o, "description", info.description)
  put(o, "websiteUrl", info.websiteUrl)
  put(o, "icons", icons(info.icons))
  return o
end

--- `contents`, one of what the server sends for `resources/read`.
function McpJson.contents(contents: Mcp.ResourceContents): Json.Value
  local o: mut {string: Json.Value} = { uri = contents.uri }
  put(o, "mimeType", contents.mimeType)
  put(o, "text", contents.text)
  put(o, "blob", contents.blob)
  return o
end

--- `c` as a value.
local function content(c: Mcp.Content): Json.Value
  local o: mut {string: Json.Value} = { type = c.type }
  put(o, "text", c.text)
  put(o, "data", c.data)
  put(o, "mimeType", c.mimeType)
  put(o, "uri", c.uri)
  put(o, "name", c.name)
  put(o, "title", c.title)
  put(o, "description", c.description)
  put(o, "size", c.size)
  if c.resource ~= nil then o["resource"] = McpJson.contents(c.resource) end
  put(o, "annotations", annotations(c.annotations))
  return o
end

local function content_list(list: {Mcp.Content}): Json.Value
  local out: mut {Json.Value} = {}
  for i, c in ipairs(list) do
    out[i] = content(c)
  end
  return Json.array(out)
end

--- `t` as `tools/list` lists it.
function McpJson.tool(t: Mcp.Tool): Json.Value
  local o: mut {string: Json.Value} = { name = t.name, inputSchema = t.inputSchema }
  put(o, "title", t.title)
  put(o, "description", t.description)
  put(o, "outputSchema", t.outputSchema)
  local a = t.annotations
  if a ~= nil then
    local hints: mut {string: Json.Value} = {}
    put(hints, "title", a.title)
    put(hints, "readOnlyHint", a.readOnlyHint)
    put(hints, "destructiveHint", a.destructiveHint)
    put(hints, "idempotentHint", a.idempotentHint)
    put(hints, "openWorldHint", a.openWorldHint)
    put(o, "annotations", hints)
  end
  put(o, "icons", icons(t.icons))
  return o
end

--- `r` as the server sends it for `tools/call`: the fields of its result.
function McpJson.tool_result(r: Mcp.ToolResult): {string: Json.Value}
  local o: mut {string: Json.Value} = { content = content_list(r.content) }
  put(o, "structuredContent", r.structuredContent)
  put(o, "isError", r.isError)
  return o
end

--- `r` as `resources/list` lists it.
function McpJson.resource(r: Mcp.Resource): Json.Value
  local o: mut {string: Json.Value} = { uri = r.uri, name = r.name }
  put(o, "title", r.title)
  put(o, "description", r.description)
  put(o, "mimeType", r.mimeType)
  put(o, "size", r.size)
  put(o, "annotations", annotations(r.annotations))
  put(o, "icons", icons(r.icons))
  return o
end

--- `t` as `resources/templates/list` lists it.
function McpJson.template(t: Mcp.ResourceTemplate): Json.Value
  local o: mut {string: Json.Value} = { uriTemplate = t.uriTemplate, name = t.name }
  put(o, "title", t.title)
  put(o, "description", t.description)
  put(o, "mimeType", t.mimeType)
  put(o, "annotations", annotations(t.annotations))
  put(o, "icons", icons(t.icons))
  return o
end

--- `p` as `prompts/list` lists it.
function McpJson.prompt(p: Mcp.Prompt): Json.Value
  local o: mut {string: Json.Value} = { name = p.name }
  put(o, "title", p.title)
  put(o, "description", p.description)
  if p.arguments ~= nil then
    local args: mut {Json.Value} = {}
    for _, a in ipairs(p.arguments) do
      local argument: mut {string: Json.Value} = { name = a.name }
      put(argument, "title", a.title)
      put(argument, "description", a.description)
      put(argument, "required", a.required)
      args[#args + 1] = argument
    end
    put(o, "arguments", Json.array(args))
  end
  put(o, "icons", icons(p.icons))
  return o
end

--- `r` as the server sends it for `prompts/get`: the fields of its result.
function McpJson.prompt_result(r: Mcp.PromptResult): {string: Json.Value}
  local messages: mut {Json.Value} = {}
  for _, m in ipairs(r.messages) do
    local message: {string: Json.Value} = { role = m.role, content = content(m.content) }
    messages[#messages + 1] = message
  end
  local o: mut {string: Json.Value} = { messages = Json.array(messages) }
  put(o, "description", r.description)
  return o
end

--- `values`, each made JSON by `each` (one of the above), as a JSON array, `[]` when there are none.
function McpJson.list<T>(values: {T}, each: function(T): Json.Value): Json.Value
  local out: mut {Json.Value} = {}
  for i, v in ipairs(values) do
    out[i] = each(v)
  end
  return Json.array(out)
end

--- `d` as the server sends it for `server/discover`, less its `_meta` and `resultType`.
function McpJson.discovery(d: Mcp.Discovery): Json.Value
  local caps: mut {string: Json.Value} = {}
  local c = d.capabilities
  for name, feature in pairs({ tools = c.tools, prompts = c.prompts }) do
    local entry: mut {string: Json.Value} = {}
    if feature.listChanged == true then entry["listChanged"] = true end
    caps[name] = entry
  end
  local resources = c.resources
  if resources ~= nil then
    local entry: mut {string: Json.Value} = {}
    if resources.listChanged == true then entry["listChanged"] = true end
    if resources.subscribe == true then entry["subscribe"] = true end
    caps["resources"] = entry
  end
  if c.completions ~= nil then
    local none: {string: Json.Value} = {}
    caps["completions"] = none
  end
  local out: mut {string: Json.Value} = { supportedVersions = McpJson.strings(d.supportedVersions), capabilities = caps }
  if d.instructions ~= nil then out["instructions"] = d.instructions end
  local info = d.serverInfo
  if info ~= nil then out["serverInfo"] = McpJson.implementation(info) end
  return out
end

return McpJson
