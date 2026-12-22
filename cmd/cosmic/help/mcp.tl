--- `cosmic mcp <action> ... [--url URL | -- program args...]`: asks a
--- Model Context Protocol server, revision 2026-07-28, and prints its
--- reply as one line of JSON. The server is a program it starts and
--- speaks to over stdio, the words after `--` (a `.tl` file first is
--- run by this program, and a name with no slash is found on the PATH),
--- or one at `--url` over Streamable HTTP, with
--- the bearer token in the variable `--token-env NAME` names. The
--- actions: `discover`, `tools`, `resources`, `templates`, `prompts`,
--- `call <tool> [json]`, `read <uri>` and `prompt <name> [json]`.
--- `--timeout` bounds each request over HTTP, and a program's whole
--- run (30 seconds). A plain `http://` URL takes a token only to a
--- loopback host. An option comes after the action, and a word of the
--- action that starts with `-` is read as one. Examples: `cosmic mcp tools
--- -- server.tl`, `cosmic mcp call add '{"a":1,"b":2}' -- server.tl`.
--- A program serves with [`cosmic.mcp.server`] and asks with
--- [`cosmic.mcp.client`]. It prints no summary. Exits 0 when it
--- got a reply, 1 when the server failed or refused or a tool's result is
--- an error, 2 for a command line it refuses, 5 for a write that failed.
--- @public

local Flags = require("cosmic.flags")

--- The options every action takes, which name the server and bound the wait.
local options: {string: boolean | Flags.Option} = {
  ["--url"] = { value = "url", about = "the server's Streamable HTTP endpoint, not a program" },
  ["--token-env"] = { value = "name", about = "url: the variable that holds the bearer token" },
  ["--timeout"] = { value = "seconds", about = "the most a request over --url, or a program's run, may take (default 30)" },
}

--- The slot after the first `--` from `from` on: the server's program, whose words are its own.
local function program(argv: {string}, from: integer): integer?
  for slot = from, #argv - 1 do
    if argv[slot] == "--" then return slot + 1 end
  end
  return nil
end

--- The action `about`, which takes `words` after its name.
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
    discover = action("What the server is: its name, version, instructions and what it offers.", "",
      { { line = "-- server.tl", about = "ask a server this program runs from server.tl" } }),
    tools = action("The tools of the server, with the arguments each takes.", "", {
      { line = "-- server.tl", about = "list the tools of a server this program runs from server.tl" },
      { line = "--url https://example.com/mcp --token-env MCP_TOKEN", about = "ask a server over HTTP, its token in $MCP_TOKEN" },
    }),
    resources = action("The resources of the server, each with its URI.", "",
      { { line = "-- server.tl", about = "list what `read` can read" } }),
    templates = action("The templates of the server's resource URIs.", "",
      { { line = "-- server.tl", about = "list the URI templates" } }),
    prompts = action("The prompts of the server, with the arguments each takes.", "",
      { { line = "-- server.tl", about = "list what `prompt` can fill" } }),
    call = action("Runs a tool, its arguments a JSON object, and prints its result.", "<tool> [json]",
      { { line = "add '{\"a\":2,\"b\":5}' -- server.tl", about = "call the tool add" } }),
    read = action("Reads a resource by its URI.", "<uri>",
      { { line = "note://one -- server.tl", about = "read the resource note://one" } }),
    prompt = action("Fills a prompt, its arguments a JSON object of strings.", "<name> [json]",
      { { line = "greet '{\"who\":\"you\"}' -- server.tl", about = "fill the prompt greet" } }),
  },
  examples = {
    { line = "tools -- server.tl", about = "list the tools of a server this program runs from server.tl" },
    { line = "call add '{\"a\":2,\"b\":5}' -- server.tl", about = "call its tool add" },
    { line = "tools --url https://example.com/mcp --token-env MCP_TOKEN", about = "ask a server over HTTP, its token in $MCP_TOKEN" },
  },
}

return command
