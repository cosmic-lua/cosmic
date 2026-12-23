--- `kv`: a key-value store served over HTTP, and its client.
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local kv = require("kv")

local function complain(why: string): integer
  Flags.std_io().err("kv: " .. why)
  return Flags.FAILED
end

local function serve(got: Flags.Parsed): integer
  local port = math.tointeger(tonumber(got.words[1] or ""))
  if port == nil or port < 0 or port > 65535 then return complain("serve needs a port") end
  local served, why = Server.serve{
    listeners = { Net.tcp("127.0.0.1", port) },
    grace_ns = Clock.ms(200),
    -- A waiting GET holds its connection, so the default of 256 would hold up the next client.
    limits = { connections = 100000, body_bytes = 1 << 30 },
    handle = kv.handler(got.integers["--max-keys"] or math.maxinteger),
    on_ready = function(addresses: {Net.Address}, _server: Net.Server)
      print("listening on 127.0.0.1:" .. tostring(assert(addresses[1]).port))
    end,
  }
  if not served then return complain(tostring(why)) end
  return 0
end

--- Sends one request to the URL the words name; its reply's body, or nil once it has complained.
local function ask(method: string, got: Flags.Parsed, body?: string): string?
  local url = got.words[1] or ""
  local reply, why = Http.request(method, url, { timeout_ns = Clock.seconds(90), body = body })
  if reply == nil then
    complain(tostring(why))
    return nil
  elseif reply.status // 100 ~= 2 then
    complain(method .. " " .. url .. ": status " .. tostring(reply.status))
    return nil
  end
  return reply.body
end

local SERVE <const>: Flags.Command = {
  about = "serve a store on the loopback; port 0 is any free one",
  usage = "[options] <port>",
  run = serve,
  spec = { ["--max-keys"] = { value = "n", integer = { min = 1 }, about = "hold at most n keys" } },
}

local COMMANDS <const>: {string: Flags.Command} = {
  serve = SERVE,
  put = { about = "set a key's value", usage = "<url> <value>", run = function(got: Flags.Parsed): integer
    local value = got.words[2]
    if value == nil then return complain("put needs a URL and a value") end
    return if ask("PUT", got, value) ~= nil then 0 else Flags.FAILED end
  end },
  get = { about = "print a key's value", usage = "<url>", run = function(got: Flags.Parsed): integer
    local value = ask("GET", got)
    if value == nil then return Flags.FAILED end
    return if Fs.put(Fs.stdout, value) then 0 else Flags.FAILED end
  end },
  rm = { about = "remove a key", usage = "<url>", run = function(got: Flags.Parsed): integer
    return if ask("DELETE", got) ~= nil then 0 else Flags.FAILED end
  end },
}

return function(argv: {string}): integer
  if argv[1] == "help" and argv[2] == nil then
    print(Flags.help(SERVE, "kv serve"))
  end
  -- A value may begin with a dash: every word after put is one.
  if argv[1] == "put" then argv = { "put", "--", table.unpack(argv, 2) } end
  return Flags.main(argv, COMMANDS, "kv")
end
