--- cosmic test/ninep_conformance/run.tl ADDRESS: checks a server of files in 9P2000.L, written in any language.
--- ADDRESS is the path of a Unix socket, or HOST:PORT. internal/cosmic/ninep_conformance.tl says which files the server
--- must have.

local Net = require("cosmic.net")
local ninep_conformance = require("internal.cosmic.ninep_conformance")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")

local function main(args: {string}): integer
  local at = args[1] or ""
  if at == "" then
    print("usage: cosmic test/ninep_conformance/run.tl ADDRESS, the path of a Unix socket or HOST:PORT")
    return 2
  end
  local host, port = at:match("^([^/]+):(%d+)$")
  local address = if host ~= nil and port ~= nil then Net.tcp(host, math.tointeger(tonumber(port)) or 0) else Net.unix(at) end
  local failed = 0
  Poll.run(function()
    failed = ninep_conformance.run(address, function(name: string, why: string?)
      print((if why == nil then "ok      " else "FAILED  " end) .. name .. (if why == nil then "" else "\n        " .. why end))
    end)
  end)
  print(("%d of %d cases passed"):format(#ninep_conformance.cases - failed, #ninep_conformance.cases))
  return if failed == 0 then 0 else 1 end
end

Proc.exit(main(arg))
