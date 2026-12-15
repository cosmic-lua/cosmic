--- Fuzz properties for what [`cosmic.mcp`] reads from a peer it does not trust: [`wire.message`] and the decoders of
--- each result, the `Bearer` challenge parser, and a server's reply to any text. Each is total, returning for whatever
--- it is handed and never raising. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Failure = require("cosmic.failure")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Server = require("cosmic.mcp.server")
local wire = require("cosmic.mcp.wire")

--- Messages as a peer sends them, to mutate.
local MESSAGES <const>: {string} = {
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"},' ..
    '"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}',
  '{"jsonrpc":"2.0","id":"a","result":{"tools":[{"name":"echo","inputSchema":{"type":"object"}}],"nextCursor":"2"}}',
  '{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"bad","data":{"x":[1,2]}}}',
  '{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":1,"total":2}}',
  '{"jsonrpc":"2.0","id":3,"result":{"resultType":"input_required","inputRequests":{"k":{"method":"elicitation/create",' ..
    '"params":{"mode":"form","message":"name?","requestedSchema":{"type":"object","properties":{"n":{"type":"string"}}}}}},' ..
    '"requestState":"s"}}',
}

--- Results as a server sends them, to mutate and hand each decoder.
local RESULTS <const>: {string} = {
  '{"tools":[{"name":"echo","description":"d","inputSchema":{"type":"object"},"outputSchema":{"type":"object"},' ..
    '"annotations":{"readOnlyHint":true}}],"nextCursor":"c"}',
  '{"content":[{"type":"text","text":"hi"},{"type":"image","data":"AA==","mimeType":"image/png"}],' ..
    '"structuredContent":{"a":1},"isError":false}',
  '{"contents":[{"uri":"file:///a","mimeType":"text/plain","text":"x"},{"uri":"file:///b","blob":"AA=="}]}',
  '{"description":"p","messages":[{"role":"user","content":{"type":"text","text":"hi"}}]}',
  '{"serverInfo":{"name":"s","version":"1"},"supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}',
  '{"resultType":"input_required","inputRequests":{"k":{"method":"elicitation/create","params":{"mode":"url",' ..
    '"message":"go","url":"https://example.com/x"}}},"requestState":"s"}',
  '{"action":"accept","content":{"n":"ada","ok":true,"k":3}}',
  '{"completion":{"values":["python","perl"],"total":2,"hasMore":false}}',
  '{"ref":{"type":"ref/resource","uri":"repo://{owner}/{name}"},"argument":{"name":"name","value":"co"},' ..
    '"context":{"arguments":{"owner":"will"}}}',
}

local CHALLENGE <const> = 'Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp", ' ..
  'error="insufficient_scope", scope="files:read files:write"'

--- Whether a refusal says why.
local function said(why?: Failure): boolean
  return why ~= nil and why.message ~= ""
end

local function fuzz_message_is_total(): Fuzz.Target
  return Fuzz.target({
    name = "read a changed message",
    requires = { "accepted", "refused" },
    gen = function(src: Fuzz.Source): string
      if src:int(0, 9) == 0 then return Fuzz.bytes(src, 200) end
      return Fuzz.mutate(src, Fuzz.pick(src, MESSAGES), 6)
    end,
    check = function(input: string): boolean, string
      local message, why = wire.message(input)
      if message == nil then
        Fuzz.label("refused")
        if not said(why) or why.code == nil then
          return false, "a refusal with no reason or no JSON-RPC code"
        end
        return true, ""
      end
      Fuzz.label("accepted")
      local id = message.id
      if id ~= nil then
        -- The id is the JSON of a string or an integer, so a reply can name it.
        local back, _ = Json.decode(id)
        if not (back is string or math.type(back) == "integer") then
          return false, "an id that is not a string or an integer"
        end
      end
      return true, ""
    end,
  })
end

local function fuzz_decoders_are_total(): Fuzz.Target
  local decoders: {function(any): boolean} = {
    function(v: any): boolean
      local r, w = wire.tools(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.tool_result_of(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.read(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.prompt_result_of(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.discovery(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.needs_of(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.elicited_of(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.resources(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.prompts(v)
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.completion_of(v)
      if r ~= nil and #r.values > Mcp.MAX_COMPLETIONS then return false end
      return r ~= nil or said(w)
    end,
    function(v: any): boolean
      local r, w = wire.completing_of(v)
      if r ~= nil and (r.prompt == nil) == (r.template == nil) then return false end
      return r ~= nil or w ~= ""
    end,
  }
  return Fuzz.target({
    name = "decode a changed result",
    requires = { "json" },
    gen = function(src: Fuzz.Source): string
      return Fuzz.mutate(src, Fuzz.pick(src, RESULTS), 6)
    end,
    check = function(input: string): boolean, string
      local decoded, _ = Json.decode(input)
      if decoded == nil then return true, "" end
      Fuzz.label("json")
      for i, decode in ipairs(decoders) do
        if not decode(decoded) then
          return false, "decoder " .. tostring(i) .. " refused with no reason"
        end
      end
      local object = Json.object_of(decoded)
      if object ~= nil then
        local e, why = wire.elicitation_of(object)
        if e == nil and not said(why) then return false, "elicitation_of refused with no reason" end
        if e ~= nil and e.url ~= nil and assert(e.url):find("^https?://") == nil then
          return false, "elicitation_of took a url that is not http or https"
        end
      end
      return true, ""
    end,
  })
end

local function test_a_challenge_is_read()
  local clean = assert(wire.challenge(CHALLENGE))
  assert(clean.error == "insufficient_scope" and clean.resource_metadata ==
      "https://mcp.example.com/.well-known/oauth-protected-resource/mcp")
  local scope = assert(clean.scope)
  assert(#scope == 2 and scope[1] == "files:read" and scope[2] == "files:write")
  -- The word inside another scheme's value is not the scheme, a comma in it included.
  assert(wire.challenge('Basic realm="bearer x"') == nil)
  assert(wire.challenge('Basic realm="a, bearer x"') == nil)
  assert(wire.challenge('Basic realm="x", Bearer error="invalid_token"') ~= nil)
  -- A Bearer challenge with nothing more is one, and a token68 before it is passed over.
  local bare = assert(wire.challenge("Bearer"))
  assert(bare.error == nil and bare.scope == nil and bare.resource_metadata == nil)
  assert(assert(wire.challenge("Negotiate abc==, Bearer error=invalid_token")).error == "invalid_token")
  -- Another scheme's parameters are its own.
  local first = assert(wire.challenge('Bearer error="invalid_token", Basic realm="r", scope="evil"'))
  assert(first.error == "invalid_token" and first.scope == nil)
  -- A token68 may hold a `/`: what follows it is not a scheme.
  assert(wire.challenge("Negotiate a/Bearer") == nil)
  assert(wire.challenge('Negotiate a/Bearer, scope="evil"') == nil)
  assert(assert(assert(wire.challenge('Negotiate a/Bearer+c=, Bearer scope="good"')).scope)[1] == "good")
  -- A quoted string where no parameter stands is passed over whole.
  assert(wire.challenge('Foo "Bearer scope=x"') == nil)
  -- An escaped quote is the value's.
  assert(assert(wire.challenge('bearer error="a\\"b,c"')).error == 'a"b,c')
end

--- A changed challenge reads as one only where it says Bearer.
local function fuzz_reading_a_changed_challenge_is_total(): Fuzz.Target
  return Fuzz.target({
    name = "read a changed challenge",
    requires = { "bearer" },
    gen = function(src: Fuzz.Source): string
      return Fuzz.mutate(src, CHALLENGE, 6)
    end,
    check = function(input: string): boolean, string
      local got = wire.challenge(input)
      if got ~= nil then Fuzz.label("bearer") end
      if got ~= nil and input:lower():find("bearer", 1, true) == nil then
        return false, "a challenge read from a header with no Bearer"
      end
      return true, ""
    end,
  })
end

--- A header made of known parameters, among other schemes, reads back as made.
local function fuzz_a_made_challenge_reads_back_as_made(): Fuzz.Target
  local NAMES <const>: {string} = { "resource_metadata", "scope", "error", "realm", "error_description" }
  local KEYS <const>: {string} = { "resource_metadata", "scope", "error" }
  return Fuzz.target({
    name = "read a made challenge",
    requires = { "quoted", "token", "another scheme first", "another scheme after" },
    gen = function(src: Fuzz.Source): string
      local parts: mut {string} = {}
      local want: mut {string: string} = {}
      if src:int(0, 2) == 0 then
        parts[#parts + 1] = Fuzz.pick(src, { 'Basic realm="a, bearer b=c"', "Negotiate abc==", "Negotiate ab/Bearer+c=",
          "Digest nonce=x, qop=auth" })
      end
      local params: mut {string} = {}
      for _ = 1, src:int(0, 5) do
        local name = Fuzz.pick(src, NAMES)
        local value = Fuzz.bytes(src, 24)
        local text: string
        if value:find("^[%w%-._~+/:]+$") ~= nil and src:int(0, 1) == 0 then
          text = value
        else
          local escaped = value:gsub('[\\"]', "\\%0")
          text = '"' .. escaped .. '"'
        end
        params[#params + 1] = (if src:int(0, 1) == 0 then name:upper() else name end) .. Fuzz.pick(src, { "=", " = " }) .. text
        if want[name] == nil then want[name] = value end
      end
      local bearer = Fuzz.pick(src, { "Bearer", "bearer", "BEARER" })
      parts[#parts + 1] = if #params > 0 then bearer .. " " .. table.concat(params, ", ") else bearer end
      if src:int(0, 2) == 0 then parts[#parts + 1] = 'Basic realm="r", scope="evil", error=evil' end
      local fields: mut {string} = { table.concat(parts, ", ") }
      for _, key in ipairs(KEYS) do
        local value = want[key]
        fields[#fields + 1] = if value ~= nil then "1" .. value else "0" end
      end
      return Fuzz.pack(fields)
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local header = fields[1] or ""
      if header:find('"', 1, true) ~= nil then Fuzz.label("quoted") end
      if header:find("=[^\" ]", 1) ~= nil then Fuzz.label("token") end
      if header:find("^Basic") ~= nil or header:find("^Negotiate") ~= nil or header:find("^Digest") ~= nil then
        Fuzz.label("another scheme first")
      end
      if header:find("scope=\"evil\"", 1, true) ~= nil then Fuzz.label("another scheme after") end
      local got = wire.challenge(header)
      if got == nil then return false, "no challenge read from a Bearer header" end
      local read_as: mut {string: string} = {}
      local metadata, error_code = got.resource_metadata, got.error
      if metadata ~= nil then read_as["resource_metadata"] = metadata end
      if error_code ~= nil then read_as["error"] = error_code end
      for i, key in ipairs(KEYS) do
        local field = fields[i + 1] or "0"
        local want: string? = if field:sub(1, 1) == "1" then field:sub(2) else nil end
        if key == "scope" then
          local words: mut {string} = {}
          for each in (want or ""):gmatch("%S+") do
            words[#words + 1] = each
          end
          local listed = got.scope
          if (want == nil) ~= (listed == nil) then
            return false, "scope read where none was given, or not read"
          end
          if listed ~= nil then
            if #listed ~= #words then
              return false, "scope read as " .. tostring(#listed) .. " words"
            end
            for j, each in ipairs(words) do
              if listed[j] ~= each then return false, "scope word " .. tostring(j) .. " differs" end
            end
          end
        elseif read_as[key] ~= want then
          return false, key .. " read as " .. tostring(read_as[key]) .. ", made as " .. tostring(want)
        end
      end
      return true, ""
    end,
  })
end

local function fuzz_a_server_answers_any_text(): Fuzz.Target
  local server = Server.new{ info = { name = "fuzzed", version = "1" }, tools = {
    {
      tool = { name = "echo", inputSchema = Mcp.object_schema({ text = { type = "string" } }) },
      call = function(args: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        return Mcp.result({ tostring(args["text"]) })
      end,
    },
  } }
  return Fuzz.target({
    name = "answer a changed request",
    requires = { "answered", "notified" },
    gen = function(src: Fuzz.Source): string
      return Fuzz.mutate(src, Fuzz.pick(src, MESSAGES), 6)
    end,
    check = function(input: string): boolean, string
      local answer = server:answer(input)
      local body = answer.body
      local asked, _ = wire.message(input)
      if asked ~= nil and asked.method ~= nil and asked.id == nil then
        Fuzz.label("notified")
        if body ~= nil then return false, "the server answered a notification" end
      end
      if body == nil then return true, "" end
      Fuzz.label("answered")
      local message, why = wire.message(body)
      if message == nil then
        return false, "the server answered what is not a message: " .. tostring(why)
      end
      if message.method ~= nil then return false, "the server answered a request with a request" end
      if (message.error == nil) == (message.result == nil) then
        return false, "an answer with both or neither of result and error"
      end
      -- A reply to a request names it; one to what is not a message names none.
      if asked == nil and message.id ~= nil then
        return false, "the answer to what is not a message names " .. tostring(message.id)
      end
      if asked ~= nil and asked.method ~= nil and asked.id ~= nil and message.id ~= asked.id then
        return false, "the answer names " .. tostring(message.id) .. ", the request " .. tostring(asked.id)
      end
      return true, ""
    end,
  })
end
