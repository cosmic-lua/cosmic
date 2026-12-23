--- `mirror`: serves a directory or an archive over HTTP, and copies one from there.
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local mirror = require("mirror")

local function complain(why: string): integer
  Flags.std_io().err("mirror: " .. why)
  return Flags.FAILED
end

local function serve(got: Flags.Parsed): integer
  local port = math.tointeger(tonumber(got.words[2] or ""))
  if port == nil or port < 0 or port > 65535 then
    return complain("serve needs a source and a port")
  end
  local source, unread = mirror.open(got.words[1] or "")
  if source == nil then return complain(unread) end
  local served, why = Server.serve{
    listeners = { Net.tcp("127.0.0.1", port) },
    grace_ns = Clock.ms(200),
    handle = mirror.handler(source),
    on_ready = function(addresses: {Net.Address}, _server: Net.Server)
      print("listening on 127.0.0.1:" .. tostring(assert(addresses[1]).port))
    end,
  }
  if not served then return complain(tostring(why)) end
  return 0
end

local function get(url: string): string?, string
  local reply, why = Http.request("GET", url, { timeout_ns = Clock.seconds(300), max_bytes = 1 << 30 })
  if reply == nil then return nil, tostring(why) end
  if reply.status ~= 200 then return nil, url .. ": status " .. tostring(reply.status) end
  return reply.body, ""
end

local COMMANDS <const>: {string: Flags.Command} = {
  serve = { about = "serve a directory or an archive on the loopback; port 0 is any free one",
    usage = "<source> <port>", run = serve },
  pull = { about = "copy what a serve serves into a directory", usage = "<url> <dest>",
    run = function(got: Flags.Parsed): integer
      local url, dest = got.words[1], got.words[2]
      if url == nil or dest == nil then return complain("pull needs a URL and a directory") end
      local pulled, why = mirror.pull(url, dest, get, function(line: string) print(line) end, "")
      if not pulled then return complain(why) end
      return 0
    end },
}

return function(argv: {string}): integer
  return Flags.main(argv, COMMANDS, "mirror")
end
