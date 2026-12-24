--- Fuzz properties for [`cosmic.wireguard.config`], which reads a file
--- that a person wrote: no text raises, a refusal shows no key of the
--- file, and what is taken holds only what [`Wireguard.new`] takes.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Codec = require("cosmic.codec")
local Fuzz = require("cosmic.fuzz")
local Test = require("cosmic.test")
local Wireguard = require("cosmic.wireguard")

Test.policy{}

local SECRET <const> = Codec.base64(("s"):rep(32))
local PUBLIC <const> = Codec.base64(("p"):rep(32))

local NAMES <const> = {
  "PrivateKey", "Address", "ListenPort", "DNS", "MTU", "PublicKey", "PresharedKey", "Endpoint", "AllowedIPs",
  "PersistentKeepalive", "PostUp", "Table", "privatekey", "Nonsense",
}
local VALUES <const> = {
  SECRET, PUBLIC, SECRET:sub(2), SECRET .. SECRET, "10.0.0.2/24", "fd00::2/64", "10.0.0.2, fd00::2", "10.0.0.0/33", "0.0.0.0/0, ::/0",
  "off", "25", "65536", "1420", "vpn.example.com:51820", "[fd00::1]:51820", "127.0.0.1:0", "10.0.0.1, home.test", "", ",", "a b",
}
local WHOLE <const> = "[Interface]\nPrivateKey = " .. SECRET .. "\nAddress = 10.0.0.2\n"

--- A file of sections and lines, most of them well formed.
local function gen(src: Fuzz.Source): string
  local out: mut {string} = {}
  if src:int(0, 3) > 0 then out[1] = WHOLE end
  while Fuzz.more(src, #out, 12) do
    local kind = src:int(0, 9)
    local line = if kind == 0 then "[Interface]"
      elseif kind <= 2 then "[Peer]\nPublicKey = " .. PUBLIC
      elseif kind == 3 then Fuzz.bytes(src, 40)
      elseif kind == 4 then "# " .. SECRET
      elseif kind == 5 then SECRET .. " = " .. Fuzz.pick(src, VALUES)
      else Fuzz.pick(src, NAMES) .. " = " .. Fuzz.pick(src, VALUES) end
    out[#out + 1] = line .. (if src:int(0, 5) == 0 then "\r\n" else "\n" end)
  end
  return table.concat(out)
end

local function fuzz_a_file_is_taken_or_refused_and_shows_no_key(): Fuzz.Target
  return Fuzz.target({
    name = "wireguard config",
    gen = gen,
    requires = { "taken", "refused" },
    check = function(text: string): boolean, string
      local config, why = Wireguard.decode(text)
      Fuzz.label(if config ~= nil then "taken" else "refused" end)
      if config == nil then
        for _, key in ipairs({ SECRET, PUBLIC }) do
          if tostring(why):find(key:sub(2, 12), 1, true) ~= nil then
            return false, "a refusal shows a key: " .. tostring(why)
          end
        end
        return true, ""
      end
      local tunnel, bad = Wireguard.new(config)
      if tunnel == nil then return false, "taken, and no tunnel made of it: " .. tostring(bad) end
      tunnel:close()
      return true, ""
    end,
  })
end
