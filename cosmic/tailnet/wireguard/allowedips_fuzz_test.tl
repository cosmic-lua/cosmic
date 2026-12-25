--- A fuzz property for [`cosmic.tailnet.wireguard.allowedips`]: a table
--- given and taken back prefixes at will routes each address as a search
--- of the whole list does.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local AllowedIps = require("cosmic.tailnet.wireguard.allowedips")
local Test = require("cosmic.test")
local Ip = require("internal.cosmic.ip")

Test.policy{}

local PEERS <const> = { "a", "b", "c" }

--- An address, in few enough values that prefixes meet: an IPv4 one, or
--- an IPv6 one that differs at its ends.
local function gen_address(src: Fuzz.Source): string
  if src:int(0, 2) > 0 then
    return ("10.%d.%d.%d"):format(src:int(0, 1), src:int(0, 3), src:int(0, 3))
  end
  return ("fd7a:%x::%x"):format(src:int(0, 3), src:int(0, 3))
end

local function gen_prefix(src: Fuzz.Source): string
  local address = gen_address(src)
  if address:find(":", 1, true) ~= nil then
    return address .. "/" .. tostring(Fuzz.pick(src, { 128, 127, 126, 64, 32, 31, 17, 16, 0 }))
  end
  return address .. "/" .. tostring(Fuzz.pick(src, { 32, 31, 30, 24, 23, 22, 16, 15, 8, 0 }))
end

-- The fields: a peer and its new prefixes for each change ("-" takes the
-- peer out), then the addresses to look up in one last field.
local function gen_changes(src: Fuzz.Source): string
  local fields: mut {string} = {}
  while Fuzz.more(src, #fields, 8) do
    local peer = Fuzz.pick(src, PEERS)
    local prefixes: mut {string} = {}
    while Fuzz.more(src, #prefixes, 5) do
      prefixes[#prefixes + 1] = gen_prefix(src)
    end
    fields[#fields + 1] = peer .. " " ..
      (if src:int(0, 4) == 4 then "-" else table.concat(prefixes, " ") end)
  end
  local addresses: mut {string} = {}
  for i = 1, 8 do
    addresses[i] = gen_address(src)
  end
  fields[#fields + 1] = table.concat(addresses, " ")
  return Fuzz.pack(fields)
end

--- One prefix held, in the plain list the table is checked against.
local record Held
  peer: string
  prefix: Ip.Prefix
end

local function packed(address: string): string
  return string.char(table.unpack(assert(Ip.address(address))))
end

--- `held` less the entries `drop` names.
local function without(held: {Held}, drop: function(Held): boolean): mut {Held}
  local kept: mut {Held} = {}
  for _, h in ipairs(held) do
    if not drop(h) then kept[#kept + 1] = h end
  end
  return kept
end

local function fuzz_a_table_routes_as_its_list_does(): Fuzz.Target
  return Fuzz.target({
    name = "wireguard allowed ips",
    gen = gen_changes,
    requires = { "routed", "to none", "taken over" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local peers = AllowedIps.new()
      local held: mut {Held} = {}
      for i = 1, #fields - 1 do
        local peer, rest = fields[i]!:sub(1, 1), fields[i]!:sub(3)
        held = without(held, function(h: Held): boolean return h.peer == peer end)
        if rest == "-" then
          peers:remove(peer)
        else
          local prefixes: mut {Ip.Prefix} = {}
          for text in rest:gmatch("%S+") do
            local prefix = assert(Ip.prefix(text))
            prefixes[#prefixes + 1] = prefix
            held = without(held, function(h: Held): boolean
              local same = h.prefix.bytes == prefix.bytes and h.prefix.bits == prefix.bits
              if same and h.peer ~= peer then Fuzz.label("taken over") end
              return same
            end)
            held[#held + 1] = { peer = peer, prefix = prefix }
          end
          peers:set(peer, prefixes)
        end
      end
      for text in fields[#fields]!:gmatch("%S+") do
        local address = packed(text)
        local best: Held? = nil
        for _, h in ipairs(held) do
          if Ip.contains(h.prefix, address) and (best == nil or h.prefix.bits > best.prefix.bits) then
            best = h
          end
        end
        local want = if best ~= nil then best.peer else nil end
        Fuzz.label(if want ~= nil then "routed" else "to none" end)
        local got = peers:lookup(address)
        if got ~= want then
          return false, ("%s goes to %s, not %s"):format(text, tostring(got), tostring(want))
        end
      end
      return true, ""
    end,
  })
end
