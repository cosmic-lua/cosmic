--- `relay`: forwards a local TCP port to a target.
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Net = require("cosmic.net")
local relay = require("relay")

local COMMAND <const>: Flags.Command = {
  about = "forward connections to 127.0.0.1:<listen-port> to <target>, a numeric IPv4 host:port",
  usage = "[options] <listen-port> <target>",
  spec = { ["--idle"] = { value = "seconds", about = "close a pair through which nothing has moved for that long" } },
}

local function complain(why: string): integer
  Flags.std_io().err("relay: " .. why)
  return Flags.FAILED
end

--- Forwards from `port` to `target` until a signal.
local function forward(port: integer, target: Net.Address, idle_ns?: integer): integer
  local count, up, down = 0, 0, 0
  local served, why = Net.serve{
    listeners = { Net.tcp("127.0.0.1", port) },
    grace_ns = 0,
    serve = function(conn: Net.Conn)
      count = count + 1
      local far, unreached = Net.connect(target, { timeout_ns = Clock.seconds(10) })
      if far == nil then
        complain(tostring(unreached))
        return
      end
      relay.pipe(conn, far, { idle_ns = idle_ns, passed = function(sent: integer, got: integer)
        up, down = up + sent, down + got
      end })
    end,
    on_ready = function(addresses: {Net.Address}, _server: Net.Server)
      print("listening on 127.0.0.1:" .. tostring(assert(addresses[1]).port))
    end,
  }
  if not served then return complain(tostring(why)) end
  print(("relayed %d connections, %d bytes up, %d bytes down"):format(count, up, down))
  return 0
end

return function(argv: {string}): integer
  if #argv == 1 and argv[1] == "help" then
    print(Flags.help(COMMAND, "relay"))
    return 0
  end
  local got, refused = Flags.parse(argv, 1, COMMAND.spec or {})
  if got == nil then return complain(tostring(refused)) end
  local port = math.tointeger(tonumber(got.words[1] or ""))
  if port == nil or port < 0 or port > 65535 then return complain("the listen port is no port") end
  local target = relay.target(got.words[2] or "")
  if target == nil or got.words[3] ~= nil then
    return complain("the target is not a numeric <host>:<port>")
  end
  local asked = got.values["--idle"]
  if asked == nil then return forward(port, target) end
  local seconds = tonumber(asked)
  if seconds == nil or seconds <= 0 or seconds > 1e9 then
    return complain("--idle takes seconds above 0")
  end
  return forward(port, target, math.ceil(seconds * Clock.seconds(1)))
end
