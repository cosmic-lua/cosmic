# MCP servers and clients

<!-- policy: loopback = { "127.0.0.1" }, profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

The Model Context Protocol (MCP) lets a program offer tools, resources and
prompts to a model's host, and lets a host ask for them. [`cosmic.mcp.server`]
serves them and [`cosmic.mcp.client`] asks a server for them, over stdio or
Streamable HTTP. Both speak revision 2026-07-28 only. That revision is
stateless: there is no `initialize` and no session, and each request names
its version and the client's capabilities in its `_meta`.

This guide builds `notes`, a server that keeps short notes, tests it, asks it
from the shell, and then shows a sandboxed tool and a server behind OAuth.

## a server

Pass a server spec to [`McpServer.new`]. [`McpServer.tool`] makes a tool
from a record of its arguments. The record defines the tool's
`inputSchema`, with each field's doc comment as its description, and the
handler receives that record. Write each field's doc comment for the
client's model, and do not put private notes there. The server checks
arguments against the schema before the handler runs. `limits` adds
constraints a type cannot express, such as `minLength`.

[`McpServer.structured_tool`] also takes a result record to define the
tool's `outputSchema`. For a tool whose arguments are known only at run
time, use [`McpServer.ToolSpec`] with a hand-written schema. A resource
template names a family of resources, and `read` fetches one by its URI.
A prompt fills in messages from its arguments, and `complete` suggests
values for an argument while a person types it.

```teal file=notes.tl
--- An MCP server of notes: a tool to add one and a tool to count them, each note a resource, and a prompt that
--- completes its argument.

local Failure = require("cosmic.failure")
local Mcp = require("cosmic.mcp")
local McpServer = require("cosmic.mcp.server")
local Shape = require("cosmic.shape")

local record Notes
  --- A server that keeps its notes in memory, for as long as it runs.
  new: function(): McpServer.Instance
end

local record AddNote
  --- the note's words
  text: string
end

local record Added
  --- the note's number, from 1
  id: integer
end

--- `count` takes no argument.
local record Count
end

local STYLES <const>: {string} = { "brief", "bullets", "detailed" }

function Notes.new(): McpServer.Instance
  local notes: mut {string} = {}
  return McpServer.new{
    info = { name = "notes", version = "1.0.0" },
    instructions = "Keeps short notes. Add one with add_note.",
    tools = {
      McpServer.structured_tool(Shape.record_of("AddNote"), Shape.record_of("Added"), {
        name = "add_note",
        description = "Adds a note and returns its number.",
        limits = { text = { minLength = 1 } },
        call = function(args: AddNote, _: McpServer.Call): (Added) | (nil, Failure)
          notes[#notes + 1] = args.text
          return { id = #notes }
        end,
      }),
      McpServer.tool(Shape.record_of("Count"), {
        name = "count",
        description = "How many notes there are.",
        call = function(_: Count, _call: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
          return Mcp.result({ tostring(#notes) })
        end,
      }),
    },
    templates = { { uriTemplate = "note://{id}", name = "note", mimeType = "text/plain" } },
    read = function(uri: string, _: McpServer.Call): ({Mcp.ResourceContents} | false) | (nil, Failure)
      local id = math.tointeger(tonumber(uri:match("^note://(%d+)$")))
      local text = if id ~= nil then notes[id] else nil end
      if text == nil then return false end
      return { { uri = uri, mimeType = "text/plain", text = text } }
    end,
    prompts = { {
      prompt = { name = "summarize", description = "Summarize the notes.",
        arguments = { { name = "style", description = "brief, bullets or detailed" } } },
      get = function(args: {string: string}, _: McpServer.Call): (Mcp.PromptResult) | (nil, Failure)
        local text = "Summarize these notes, " .. (args["style"] or "brief") .. ":\n" .. table.concat(notes, "\n")
        return { messages = { { role = "user", content = Mcp.text(text) } } }
      end,
    } },
    complete = function(asked: Mcp.Completing, _: McpServer.Call): (Mcp.Completion) | (nil, Failure)
      local fits: mut {string} = {}
      for _, style in ipairs(STYLES) do
        if style:sub(1, #asked.value) == asked.value then fits[#fits + 1] = style end
      end
      return { values = fits }
    end,
  }
end

return Notes
```

[`McpServer.Instance.main`] runs the server over stdio by default.
`--http host:port` serves Streamable HTTP instead. Pass
`--token-env NAME` to name the environment variable holding the bearer
token that each request must carry (at least 16 bytes), or pass
`--anyone` on a loopback host only. `--help` lists the options.

```teal file=main.tl
local Notes = require("notes")

return function(argv: {string}): integer
  return Notes.new():main(argv)
end
```

## test it

[`McpServer.Instance.answer`] takes one message as text and returns the
reply, with no stdio and no HTTP. A test sends it requests as a client
would, each with its `_meta`, and reads the JSON that comes back.

```teal file=notes_test.tl
local Json = require("cosmic.json")
local McpServer = require("cosmic.mcp.server")
local Notes = require("notes")

--- The request `method` with `params`, as a client of revision 2026-07-28 sends it.
local function request(method: string, params: {string: Json.Value}): string
  local none: {string: Json.Value} = {}
  local with: mut {string: Json.Value} = { _meta = {
    ["io.modelcontextprotocol/protocolVersion"] = "2026-07-28",
    ["io.modelcontextprotocol/clientCapabilities"] = none,
  } }
  for k, v in pairs(params) do with[k] = v end
  return assert(Json.encode({ jsonrpc = "2.0", id = 1, method = method, params = with }))
end

--- The result the server returns for `method`.
local function result(server: McpServer.Instance, method: string, params: {string: Json.Value}): {string: Json.Value}
  local said = assert(Json.decode_object(assert(server:answer(request(method, params)).body)))
  local got = assert(Json.object_of(said["result"]), tostring(said["error"]))
  return got
end

local function test_a_note_added_is_read_back()
  local server = Notes.new()
  local added = result(server, "tools/call", { name = "add_note", arguments = { text = "milk" } })
  assert(assert(Json.object_of(added["structuredContent"]))["id"] == 1)
  local read = result(server, "resources/read", { uri = "note://1" })
  local first = assert(Json.object_of(assert(Json.array_of(read["contents"]))[1]))
  assert(first["text"] == "milk")
end

local function test_a_style_is_completed()
  local done = result(Notes.new(), "completion/complete",
    { ref = { type = "ref/prompt", name = "summarize" }, argument = { name = "style", value = "b" } })
  local values = assert(Json.array_of(assert(Json.object_of(done["completion"]))["values"]))
  assert(#values == 2 and values[1] == "brief" and values[2] == "bullets")
end
```

## ask it from the shell

`cosmic test` runs the tests. `cosmic mcp` starts the program after `--`,
asks it one thing over stdio, and prints the reply as one line of JSON:

```sh
cosmic test --quiet
cosmic mcp call add_note '{"text":"milk"}' -- main.tl
cosmic mcp prompts -- main.tl
cosmic mcp call add_note '{"text":""}' -- main.tl # exits 1
```

```output
test: 2 tests passed
{"content":[{"text":"{\"id\":1}","type":"text"}],"structuredContent":{"id":1}}
[{"arguments":[{"description":"brief, bullets or detailed","name":"style"}],"description":"Summarize the notes.","name":"summarize"}]
{"content":[{"text":"the arguments do not hold to the tool's inputSchema: /text: the string is shorter than 1 (minLength)","type":"text"}],"isError":true}
```

The server keeps its notes only while it runs, so each command starts
with none. When arguments do not match the schema, the server returns an
error result without calling the handler, and the command exits 1.
`--quiet` leaves out the figures of a test run that passes.

## give it to cosmic agent

[`cosmic agent`](agent.md#mcp-servers) calls the servers that
`~/.config/cosmic/mcp.json` lists, or the file that its `--mcp` option
names. Each server is either a `url` or a program given by its absolute
path, outside every directory that the agent's tools may write:

```text
{"servers": {
  "notes": {"command": ["/usr/local/bin/notes"], "description": "short notes"},
  "docs":  {"url": "https://docs.example.com/mcp"}
}}
```

The program starts in `/`, and runs in a sandbox that reaches only
itself, the system's files and what a `policy` beside its `command`
grants. Requests to a `url` server carry no credentials: the file takes
no token and no OAuth sign-in. `cosmic docs cosmic.agent.mcp` has the
whole form, and `cosmic agent prompt` shows the servers as the model
reads them.

## ask it from a program

[`McpClient.spawn`] starts a server and speaks to it over stdio. Each method
returns its result, or nil and a [`Failure`]. A refusal from the server
carries its JSON-RPC code in `code`. `timeout_ns` bounds the server's whole
run from its start, not one request: here the server ends 30 s after it
starts. Pass [`Child.FOREVER`] for a long session. For a server you did not
write, pass `policy` too, so that it runs under a policy.

```teal
local Clock = require("cosmic.clock")
local McpClient = require("cosmic.mcp.client")

local session = assert(McpClient.spawn({ "cosmic", "main.tl" }, { timeout_ns = Clock.seconds(30) }))
local added = assert(session:call("add_note", { text = "milk" }))
assert(added.isError ~= true)
local styles = assert(session:complete({ prompt = "summarize", argument = "style", value = "d" }))
assert(styles.values[1] == "detailed")
assert(session:close())
```

## a tool in a sandbox

[`McpServer.command`] makes a tool from a program. The program reads the
call's arguments as a JSON object on stdin, and what it prints becomes
the result. It runs under a sandbox policy that blocks everything it
does not grant, including the server's files, sockets and environment.
The `system` profile grants the host's programs and libraries, plus the
few files under /etc a libc reads to start (such as passwd and group).

A call returns an error result if it runs past its time limit, writes
too much, or arrives while `concurrency` calls (4 by default) are
already running. When the program exits with a non-zero status, the
error result's text is its stderr (or its stdout), up to 16 KiB, and the
client reads it. Do not print anything you would not show the client.

```teal
local Mcp = require("cosmic.mcp")
local McpServer = require("cosmic.mcp.server")

local word_count = McpServer.command{
  tool = {
    name = "word_count",
    description = "Counts the words of the call's arguments, as JSON.",
    inputSchema = Mcp.object_schema({ text = { type = "string" } }, { "text" }),
  },
  argv = { "/usr/bin/wc", "-w" },
  policy = { grants = { { profile = "system" } } },
}
local server = McpServer.new{ info = { name = "words", version = "1" }, tools = { word_count } }
assert(server:serve_stdio())
```

## over HTTP, with a token

[`McpServer.Instance.handler`] serves the endpoint under
[`cosmic.http.server`]. [`McpServer.bearer`], given as `authorize`, lets in
only a request that carries the token, which must be at least 16 bytes. A
request without it gets HTTP 401. A client sends the token in its
`Authorization` header. A plain `http://` endpoint is safe for this only on
loopback. Elsewhere, put TLS in front of it, or use OAuth as the next section
shows. Here the server and its client run in one program. The client with
the token gets the tools, and one without it gets HTTP 401.

```teal
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local HttpServer = require("cosmic.http.server")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local McpClient = require("cosmic.mcp.client")
local McpServer = require("cosmic.mcp.server")
local Net = require("cosmic.net")
local Rand = require("cosmic.rand")

local server = McpServer.new{ info = { name = "notes", version = "1" }, tools = { {
  tool = { name = "count", inputSchema = Mcp.object_schema({}) },
  call = function(_: {string: Json.Value}, _: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ "0" })
  end,
} } }
-- A real server reads its token from where it is kept, as `--token-env`
-- does. This one makes a new one.
local bytes = assert(Rand.entropy(32))
local token = Codec.hex(bytes)
assert(HttpServer.serve{
  listeners = { Net.tcp("127.0.0.1", 0) },
  handle = server:handler{ authorize = McpServer.bearer(token) },
  on_ready = function(addresses: {Net.Address}, running: Net.Server)
    local url = "http://127.0.0.1:" .. tostring(assert(addresses[1]).port) .. "/mcp"
    local session = McpClient.http(url, { timeout_ns = Clock.seconds(30),
      headers = { Authorization = "Bearer " .. token } })
    local tools = assert(session:tools())
    print(#tools, assert(tools[1]).name)
    local stranger = McpClient.http(url, { timeout_ns = Clock.seconds(30) })
    local _, why = stranger:tools()
    print(tostring(why):match("401") ~= nil)
    running:stop()
  end,
})
```

```output
1	count
true
```

## over HTTP, behind OAuth

With `oauth` in place of `authorize`, the endpoint is an OAuth 2.1
resource server. Each request needs an access token that `verify`
accepts. A request with no token gets HTTP 401 with a challenge that
says where the authorization server is.

[`McpServer.jwt`] accepts a JWT access token only when:

- the authorization server's keys signed it
- its `iss` is that server
- its `aud` holds this endpoint
- its `typ` is `at+jwt`
- it has a `sub` and an `exp`, and it is within its time

A tool's `scopes` list the scopes a call needs. A token without them
gets HTTP 403, and the client signs in again for them. The endpoint here
listens on loopback, behind a proxy that ends TLS for
`https://notes.example.com`.

```teal
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local HttpServer = require("cosmic.http.server")
local Jose = require("cosmic.jose")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local McpServer = require("cosmic.mcp.server")
local Net = require("cosmic.net")

-- The authorization server's JWKS, as its jwks_uri serves it.
local jwks = assert(Json.decode_object(assert(Fs.read("jwks.json"))))
local server = McpServer.new{ info = { name = "notes", version = "1" }, tools = { {
  tool = { name = "count", inputSchema = Mcp.object_schema({}) },
  scopes = { "notes:read" },
  call = function(_: {string: Json.Value}, call: McpServer.Call): (Mcp.ToolResult) | (nil, Failure)
    return Mcp.result({ "no notes yet for " .. assert(call.grant).subject })
  end,
} } }
local handle = server:handler{ oauth = {
  resource = "https://notes.example.com/mcp",
  authorization_servers = { "https://auth.example.com" },
  scopes = { "notes:read" },
  verify = McpServer.jwt{ issuer = "https://auth.example.com", keys = assert(Jose.keys(jwks)) },
} }
assert(HttpServer.serve{ listeners = { Net.tcp("127.0.0.1", 8080) }, handle = handle })
```

A client of such an endpoint names its OAuth client id, and how to show a
person the authorization URL. It finds the authorization server from the
401, signs in with PKCE and a redirect to its own listener on 127.0.0.1,
sends the token only to this endpoint, and refreshes it when it is
refused. When the refreshed token is refused too, it signs in again.

```teal
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local McpClient = require("cosmic.mcp.client")

local session = McpClient.http("https://notes.example.com/mcp", { timeout_ns = Clock.seconds(30), oauth = {
  client_id = "notes-desktop",
  open = function(url: string): (true) | (nil, Failure)
    print("sign in at " .. url)
    return true
  end,
} })
local count, why = session:call("count")
assert(count ~= nil, tostring(why))
```

## what is left out

Revision 2026-07-28 deprecates sampling, roots and logging, so cosmic has
none of them. Elicitation is there: a handler asks the person for input with
`call.elicit`, and the client replies through its `elicit` option.

[`Child.FOREVER`]: ../../cosmic/child/init.tl
[`cosmic.http.server`]: ../../cosmic/http/server.tl
[`cosmic.mcp.client`]: ../../cosmic/mcp/client.tl
[`cosmic.mcp.server`]: ../../cosmic/mcp/server.tl
[`Failure`]: ../../cosmic/failure.tl
[`McpClient.spawn`]: ../../cosmic/mcp/client.tl
[`McpServer.bearer`]: ../../cosmic/mcp/server.tl
[`McpServer.command`]: ../../cosmic/mcp/server.tl
[`McpServer.Instance.answer`]: ../../cosmic/mcp/server.tl
[`McpServer.Instance.handler`]: ../../cosmic/mcp/server.tl
[`McpServer.Instance.main`]: ../../cosmic/mcp/server.tl
[`McpServer.jwt`]: ../../cosmic/mcp/server.tl
[`McpServer.new`]: ../../cosmic/mcp/server.tl
[`McpServer.structured_tool`]: ../../cosmic/mcp/server.tl
[`McpServer.tool`]: ../../cosmic/mcp/server.tl
[`McpServer.ToolSpec`]: ../../cosmic/mcp/server.tl
