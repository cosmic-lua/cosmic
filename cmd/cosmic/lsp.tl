--- The `lsp` verb: its command line, which says where [`internal.build.lsp`]'s server listens.

local Flags = require("cosmic.flags")
local Ip = require("cosmic.net.ip")
local Net = require("cosmic.net")
local Verb = require("cmd.cosmic.help.lsp")
local bare = require("internal.build.bare")
local lsp = require("internal.build.lsp")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Returns the address `--listen` names, or nil if `word` is invalid. `port` alone uses the loopback address. A host
--- must be a numeric IPv4 address or an IPv6 address in brackets.
local function listen_address(word: string): Net.Address?
  local host, port = word:match("^%[(.+)%]:(%d+)$")
  if host ~= nil and Ip.ipv6(host) == nil then return nil end
  if host == nil then
    host, port = word:match("^([^:]+):(%d+)$")
    if host ~= nil and Ip.ipv4(host) == nil then return nil end
  end
  if host == nil then host, port = "127.0.0.1", word:match("^(%d+)$") end
  if port == nil then return nil end
  local number = math.tointeger(tonumber(port))
  if number == nil or number > 65535 then return nil end
  return Net.tcp(host, number)
end

--- Runs the parsed `cosmic lsp` command line.
local function run(read: verb_spec.Read): integer
  local parsed = read.line
  local refuse = Flags.refuser(Verb, "cosmic lsp", bare.complainer("lsp", bare.err))
  local given = parsed.words[1]
  if given ~= nil then
    return refuse("takes no words, given " .. bare.shown(given))
  end
  local none: {string} = {}
  local listeners: mut {Net.Address} = {}
  for _, word in ipairs(parsed.all["--listen"] or none) do
    local address = listen_address(word)
    if address == nil then
      return refuse("--listen takes [host:]port, a numeric IPv4 host or an IPv6 one in brackets, given " .. bare.shown(word))
    end
    listeners[#listeners + 1] = address
  end
  for _, path in ipairs(parsed.all["--socket"] or none) do
    if path == "" then return refuse("--socket takes a file's path, given " .. bare.shown(path)) end
    listeners[#listeners + 1] = Net.unix(path)
  end
  if parsed.set["--stdio"] == true and #listeners > 0 then
    return refuse("--stdio serves one editor, and takes no --listen or --socket")
  end
  return lsp.serve(listeners, read.argv)
end

--- The `lsp` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "lsp",
  parsed = run,
  bare = true,
  fresh = true,
  reads = true,
  exits = "`lsp` speaks the Language Server Protocol on its standard output and " ..
    "exits 0 after `shutdown`, at `exit` or the stream's end, 1 at an `exit` or an end " ..
    "with no `shutdown` before it or a stream that breaks; listening, it exits 0 when " ..
    "SIGHUP, SIGINT or SIGTERM stops it and 5 when it cannot listen, such as when a socket file already exists; " ..
    "2 for a command line it refuses.",
  passthrough = "it serves until its editor exits, which a case of the verb list cannot be",
  guide = "none: an editor starts it, not a person",
  tests = { "internal.build.lsp.check_test", "internal.build.lsp.dependents_test", "internal.build.lsp.handoff_test", "internal.build.lsp.handoff_tool_test", "internal.build.lsp.lines_test", "internal.build.lsp.protocol_test", "internal.build.lsp.session_test",
    "internal.build.lsp.source_test", "internal.build.lsp.tool_test" },
}

return verb
