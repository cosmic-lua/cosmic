local Fuzz = require("cosmic.fuzz")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local function gen_host(src: Fuzz.Source): string
  local mode = src:int(0, 3)
  if mode == 0 then return "127.0.0.1" end
  if mode == 1 then return "::1%" .. Fuzz.bytes(src, 32) end
  if mode == 2 then return "127.0.0.1\0" .. Fuzz.bytes(src, 32) end
  local parts: mut {string} = { "127" }
  while Fuzz.more(src, #parts, 6) do
    local part = tostring(src:int(0, 512))
    if src:int(0, 3) == 0 then part = "0" .. part end
    parts[#parts + 1] = part
  end
  return table.concat(parts, ".")
end

--- An independent dotted-quad model; every accepted host generated here
--- is in 127/8, so binding needs only the worker's own loopback.
local function dotted_quad(host: string): boolean
  local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a == nil or b == nil or c == nil or d == nil then return false end
  for _, part in ipairs({ a, b, c, d }) do
    local value = tonumber(part)
    if (#part > 1 and part:sub(1, 1) == "0") or value == nil or value > 255 then return false end
  end
  return true
end

local function fuzz_numeric_hosts_match_the_strict_syntax_before_binding(): Fuzz.Target
  return Fuzz.target({
    name = "net numeric host syntax",
    gen = gen_host,
    requires = { "bound", "refused" },
    shares = { bound = 0.1, refused = 0.2 },
    check = function(host: string): boolean, string
      local expected = dotted_quad(host)
      local bound, why = Net.datagram(Net.udp(host, 0))
      if bound ~= nil then
        local _, _ = bound:close()
        if not expected then return false, "bound an invalid numeric host" end
        Fuzz.label("bound")
      else
        -- macOS gives its loopback interface 127.0.0.1 alone: the kernel's word for another says that the syntax was taken.
        if expected and host ~= "127.0.0.1" and assert(sys.uname()).sysname ~= "Linux" and why.kind == "system" and
            sys.errno_name(why.errno) == "EADDRNOTAVAIL" then
          return true, ""
        end
        if expected then return false, "a valid loopback was refused: " .. tostring(why) end
        if not why.message:find("not a numeric", 1, true) then
          return false, "refused after parsing: " .. tostring(why)
        end
        Fuzz.label("refused")
      end
      return true, ""
    end,
  })
end
