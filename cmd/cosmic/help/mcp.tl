--- `cosmic mcp <action> ... [--url URL | -- program args...]`: asks a Model Context Protocol server (revision
--- 2026-07-28) and prints its reply as one line of JSON.
---
--- The server is either a program or an HTTP endpoint:
---
--- - The words after `--` name a program to start and speak to over stdio. If the first word is a `.tl` file, or a path
---   with a slash to a folder that holds a `main.tl`, cosmic runs it. A name with no slash is found on the PATH.
--- - `--url` connects over Streamable HTTP, with the bearer token from the environment variable named by
---   `--token-env NAME`. A plain `http://` URL allows a token only for a loopback host.
---
--- The actions are `discover`, `tools`, `resources`, `templates`, `prompts`, `call <tool> [json]`, `read <uri>` and
--- `prompt <name> [json]`.
---
--- `--timeout` bounds each HTTP request or a program's whole run (default 30 seconds). Options come after the action,
--- and a word of the action that starts with `-` is read as an option.
---
--- Examples: `cosmic mcp tools -- server.tl`, `cosmic mcp call add '{"a":1,"b":2}' -- server.tl`.
---
--- A program serves with [`cosmic.mcp.server`] and asks with [`cosmic.mcp.client`].
--- @public

local Flags = require("cosmic.flags")

--- The options every action takes, which name the server and bound the wait.
local options: {string: boolean | Flags.Option} = {
  ["--url"] = { value = "url", about = "connect to a Streamable HTTP endpoint instead of a program" },
  ["--token-env"] = { value = "name", about = "with --url, read the bearer token from this environment variable" },
  ["--timeout"] = { value = "seconds", about = "limit how long a --url request or a program run may take (default 30)" },
}

--- Returns the index after the first `--` from `from` on, where the server's program and its own arguments begin, or
--- nil if none follows.
local function program(argv: {string}, from: integer): integer?
  for slot = from, #argv - 1 do
    if argv[slot] == "--" then return slot + 1 end
  end
  return nil
end

--- Returns a command for an action described by `about`, taking `words` after its name.
local function action(about: string, words: string, examples: {Flags.Example}): Flags.Command
  return {
    about = about,
    usage = (if words ~= "" then words .. " " else "" end) .. "[options] [-- program...]",
    spec = options,
    rest = program,
    examples = examples,
  }
end

local command: Flags.Command = {
  about = "ask an MCP server, or run its tools",
  usage = "<call|discover|prompt|prompts|read|resources|templates|tools> ...",
  subcommands = {
    discover = action("show the server's name, version, instructions and what it offers", "",
      { { line = "-- server.tl", about = "ask a server started from server.tl" } }),
    tools = action("list the server's tools and the arguments each takes", "", {
      { line = "-- server.tl", about = "list the tools of a server started from server.tl" },
      { line = "--url https://example.com/mcp --token-env MCP_TOKEN", about = "ask a server over HTTP, using the token in $MCP_TOKEN" },
    }),
    resources = action("list the server's resources and their URIs", "",
      { { line = "-- server.tl", about = "list what `read` can read" } }),
    templates = action("list the server's resource URI templates", "",
      { { line = "-- server.tl", about = "list the URI templates" } }),
    prompts = action("list the server's prompts and the arguments each takes", "",
      { { line = "-- server.tl", about = "list what `prompt` can fill" } }),
    call = action("run a tool with a JSON object of arguments and print its result", "<tool> [json]",
      { { line = "add '{\"a\":2,\"b\":5}' -- server.tl", about = "call the tool add" } }),
    read = action("read a resource by its URI", "<uri>",
      { { line = "note://one -- server.tl", about = "read the resource note://one" } }),
    prompt = action("fill a prompt with a JSON object of string arguments", "<name> [json]",
      { { line = "greet '{\"who\":\"you\"}' -- server.tl", about = "fill the prompt greet" } }),
  },
  examples = {
    { line = "tools -- server.tl", about = "list the tools of a server started from server.tl" },
    { line = "call add '{\"a\":2,\"b\":5}' -- server.tl", about = "call its tool add" },
    { line = "tools --url https://example.com/mcp --token-env MCP_TOKEN", about = "ask a server over HTTP, using the token in $MCP_TOKEN" },
  },
}

return command
