--- Fuzz properties for [`cosmic.relay.address`], which reads addresses out
--- of DNS responses, untrusted bytes: no text raises it; an IPv6 address
--- reads as the 16 bytes it was written from, however it is spelled; an
--- address that carries an IPv4 one is refused undecoded;
--- and a literal grant opens its address alone, and selection keeps every allowed
--- address, in order. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs
--- (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local relay_address = require("cosmic.relay.address")
local String = require("cosmic.string")

local NONE: {string} = {}
local NO_OWN: {{integer}} = {}

--- Octets at the edges of the classes' ranges, and neighbours.
local EDGES <const>: {integer} = { 0, 1, 9, 10, 11, 15, 16, 31, 32, 63, 64, 99, 100, 101, 126, 127,
  128, 167, 168, 169, 170, 171, 172, 173, 191, 192, 197, 198, 199, 200, 202, 203, 204, 223, 224,
  239, 240, 253, 254, 255 }

local function octet(src: Fuzz.Source): integer
  if src:int(0, 3) == 0 then return src:int(0, 255) end
  return Fuzz.pick(src, EDGES)
end

local function four(src: Fuzz.Source): {integer}
  return { octet(src), octet(src), octet(src), octet(src) }
end

local function dotted(b: {integer}): string
  return table.concat(b, ".")
end

local function gen_group(src: Fuzz.Source): integer
  local kind = src:int(0, 3)
  if kind == 0 then return 0 end
  if kind == 1 then
    return Fuzz.pick(src, { 1, 0x64, 0xff9b, 0xffff, 0x2002, 0x2001, 0xfe80, 0xfd00, 0xfc00, 0xff00, 0x0db8, 0xec2, 0x254 })
  end
  return src:int(0, 0xffff)
end

--- The IPv6 text of the groups `g`, the run from `at` of `count` zero groups
--- written "::" (when `count` is at least 1 and they are zero), in `upper`
--- case, with its last two groups as a dotted quad when `tail`.
local function render(g: {integer}, at: integer, count: integer, upper: boolean, tail: boolean): string
  local run = count >= 1 and at >= 1 and at + count - 1 <= 8
  if run then
    for i = at, at + count - 1 do
      if g[i] ~= 0 then run = false end
    end
  end
  local function group(i: integer): integer
    local value = assert(g[i], "g holds the eight groups")
    return value
  end
  local function part(i: integer): string
    if tail and i == 7 then
      local seventh, eighth = group(7), group(8)
      return dotted({ seventh >> 8, seventh & 0xff, eighth >> 8, eighth & 0xff })
    end
    if tail and i == 8 then return "" end
    local text = ("%x"):format(group(i))
    if upper then text = text:upper() end
    return text
  end
  local function list(from: integer, to: integer): string
    local out: mut {string} = {}
    for i = from, to do
      local text = part(i)
      if text ~= "" then out[#out + 1] = text end
    end
    return table.concat(out, ":")
  end
  if run and tail and at + count - 1 >= 7 then run = false end
  if not run then return list(1, 8) end
  return list(1, at - 1) .. "::" .. list(at + count, 8)
end

--- Text near an address: valid ones, their mutations and token soup.
local TOKENS <const> = { "0", "1", "10", "ff", "ffff", "12345", ":", "::", ".", "1.2.3.4", "255",
  "256", "00", "%", "g", "-", " ", "\0", "[", "]", "/", "::ffff:", "64:ff9b::", "2002:", "fe80::" }

local function gen_text(src: Fuzz.Source): string
  local mode = src:int(0, 3)
  if mode == 0 then return Fuzz.bytes(src, 48) end
  if mode == 1 then
    local out: mut {string} = {}
    while Fuzz.more(src, #out, 20) do out[#out + 1] = Fuzz.pick(src, TOKENS) end
    return table.concat(out)
  end
  local sample: string
  if mode == 2 then
    sample = dotted(four(src))
  else
    local g: mut {integer} = {}
    for i = 1, 8 do
      g[i] = gen_group(src)
    end
    sample = render(g, src:int(1, 8), src:int(0, 8), src:int(0, 1) == 1, src:int(0, 1) == 1)
  end
  return Fuzz.mutate(src, sample, 3)
end

local function fuzz_no_text_raises_the_parser_or_the_check(): Fuzz.Target
  return Fuzz.target({
    name = "relay address never raises",
    gen = gen_text,
    requires = { "ipv4", "ipv6", "rejected" },
    shares = { ipv4 = 0.02, ipv6 = 0.02, rejected = 0.1 },
    check = function(text: string): boolean, string
      local ok, parsed = pcall(relay_address.parse, text)
      if not ok then return false, "parse raised: " .. tostring(parsed) end
      local checked, allowed, why = pcall(relay_address.check, text, 443, { (if text:find(":", 1, true) then "[" .. text .. "]" else text end) .. ":443" }, NO_OWN)
      if not checked then return false, "check raised: " .. tostring(allowed) end
      local selected, picked, reason = pcall(relay_address.permitted,
        { { address = text, family = "inet" } }, 443, NONE, NO_OWN)
      if not selected then return false, "permitted raised: " .. tostring(picked) end
      local bytes = parsed as {integer}? -- checked: cast_refused
      if bytes == nil then
        Fuzz.label("rejected")
        if allowed then return false, "allowed text that is no address" end
        if picked ~= nil then return false, "selected text that is no address" end
        return true, ""
      end
      Fuzz.label(if #bytes == 4 then "ipv4" else "ipv6" end)
      if #bytes ~= 4 and #bytes ~= 16 then return false, "bytes of length " .. tostring(#bytes) end
      for _, b in ipairs(bytes) do
        if math.type(b) ~= "integer" or b < 0 or b > 255 then return false, "byte out of range" end
      end
      if not allowed then
        return false, "an address its own grant does not open: " .. tostring(why)
      end
      return true, tostring(reason)
    end,
  })
end

--- Sixteen bytes from eight drawn groups.
local function gen_bytes16(src: Fuzz.Source): string
  local out: mut {string} = {}
  for _ = 1, 8 do
    local g = gen_group(src)
    out[#out + 1] = string.char(g >> 8, g & 0xff)
  end
  return table.concat(out)
end

--- The `at`th field of an input `gen` packed.
local function field(fields: {string}, at: integer): string
  local value = assert(fields[at], "the input packs field " .. tostring(at))
  return value
end

local function groups_of(bytes: string): {integer}
  local g: mut {integer} = {}
  for i = 1, 8 do
    g[i] = String.byte_at(bytes, 2 * i - 1) * 256 + String.byte_at(bytes, 2 * i)
  end
  return g
end

--- How `bytes` is written, in the spelling `style` (four bytes: where a
--- run of zero groups starts and how long it is, upper case, an IPv4 tail)
--- chooses.
local function spelled(bytes: string, style: string): string
  return render(groups_of(bytes), String.byte_at(style, 1), String.byte_at(style, 2),
    String.byte_at(style, 3) == 1, String.byte_at(style, 4) == 1)
end

local function gen_style(src: Fuzz.Source): string
  return string.char(src:int(1, 8), src:int(0, 8), src:int(0, 1), src:int(0, 1))
end

local function fuzz_an_ipv6_address_reads_as_the_bytes_it_was_written_from(): Fuzz.Target
  return Fuzz.target({
    name = "relay address ipv6 round trip",
    gen = function(src: Fuzz.Source): string
      local bytes, style = gen_bytes16(src), gen_style(src)
      if src:int(0, 2) > 0 then
        -- Zero the run the style compresses, so that it can be.
        local at, count = String.byte_at(style, 1), String.byte_at(style, 2)
        local zeroed: mut {string} = {}
        for i = 1, 8 do
          local inside = i >= at and i < at + count
          zeroed[i] = if inside then "\0\0" else bytes:sub(2 * i - 1, 2 * i) end
        end
        bytes = table.concat(zeroed)
      end
      return Fuzz.pack({ bytes, style })
    end,
    requires = { "compressed", "tail", "plain" },
    shares = { compressed = 0.2, tail = 0.1, plain = 0.05 },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local bytes = field(fields, 1)
      local text = spelled(bytes, field(fields, 2))
      local parsed = relay_address.parse(text)
      if parsed == nil then return false, "refused " .. text end
      if string.char(table.unpack(parsed)) ~= bytes then
        return false, text .. " read as other bytes"
      end
      Fuzz.label(if text:find("::", 1, true) then "compressed" else "plain" end)
      if text:find(".", 1, true) then Fuzz.label("tail") end
      return true, ""
    end,
  })
end

--- Which prefix carries the IPv4 address `v4`: the 16 bytes, filled with
--- `filler` where the form leaves bits free: 0 is IPv4-mapped, 1 IPv4-compatible,
--- 2 NAT64 in 64:ff9b::/96 and 3 the local-use 64:ff9b:1::/48 laid out as
--- RFC 6052 would, which the relay refuses rather than decodes.
local function carrying(form: integer, v4: {integer}, filler: string): string
  if form == 0 then
    return string.rep("\0", 10) .. "\xff\xff" .. string.char(table.unpack(v4))
  elseif form == 1 then
    return string.rep("\0", 12) .. string.char(table.unpack(v4))
  elseif form == 2 then
    return "\0\x64\xff\x9b" .. string.rep("\0", 8) .. string.char(table.unpack(v4))
  end
  -- RFC 6052 /48: the address in octets 6-7 and 9-10 (0-based), the u octet
  -- between them and the suffix after being free.
  local octets = string.char(table.unpack(v4))
  return "\0\x64\xff\x9b\0\x01" .. octets:sub(1, 2) .. string.char(String.byte_at(filler, 1)) ..
    octets:sub(3, 4) .. filler:sub(2, 6)
end

local function fuzz_an_address_carrying_ipv4_is_refused_whatever_it_carries(): Fuzz.Target
  return Fuzz.target({
    name = "relay address embedded forms",
    gen = function(src: Fuzz.Source): string
      local v4 = four(src)
      return Fuzz.pack({ string.char(src:int(0, 3), src:int(0, 1), table.unpack(v4)),
        gen_bytes16(src), gen_style(src) })
    end,
    requires = { "refused", "own" },
    shares = { refused = 0.9, own = 0.3 },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local carried = field(fields, 1)
      local form, own_mode = String.byte_at(carried, 1), String.byte_at(carried, 2)
      local v4 = { carried:byte(3, 6) }
      local text = spelled(carrying(form, v4, field(fields, 2)), field(fields, 3))
      local own = if own_mode == 0 then relay_address.own_addresses({ dotted(v4) }) else NO_OWN end
      if own_mode == 0 then Fuzz.label("own") end
      local got, why = relay_address.check(text, 443, NONE, own)
      if got then return false, text .. " is allowed though it carries " .. dotted(v4) end
      if tostring(why):find("carrying", 1, true) then
        return false, "the reason decodes the carried address: " .. tostring(why)
      end
      Fuzz.label("refused")
      return true, ""
    end,
  })
end

--- An address, spelled in one of the ways of the classes above.
local function gen_address(src: Fuzz.Source): string
  local kind = src:int(0, 2)
  if kind == 0 then return dotted(four(src)) end
  if kind == 1 then return spelled(gen_bytes16(src), gen_style(src)) end
  return spelled(carrying(src:int(0, 3), four(src), gen_bytes16(src)), gen_style(src))
end

local function target(address: string, port: integer): string
  return (if address:find(":", 1, true) then "[" .. address .. "]" else address end) .. ":" .. tostring(port)
end

local function fuzz_a_grant_opens_its_address_and_selection_keeps_every_allowed_in_order(): Fuzz.Target
  return Fuzz.target({
    name = "relay address grants and selection",
    gen = function(src: Fuzz.Source): string
      local list: mut {string} = {}
      -- A fourth of the lists hold only addresses a whole class refuses.
      local refused = src:int(0, 3) == 0
      while Fuzz.more(src, #list, 8) do
        if refused then
          local first = Fuzz.pick(src, { 0, 10, 127, 224, 240, 255 })
          list[#list + 1] = dotted({ first, octet(src), octet(src), octet(src) })
        else
          list[#list + 1] = gen_address(src)
        end
      end
      return Fuzz.pack(list)
    end,
    requires = { "picked", "several", "none", "granted" },
    shares = { picked = 0.2, several = 0.05, none = 0.05, granted = 0.5 },
    check = function(input: string): boolean, string
      local list = Fuzz.unpack(input)
      local port = 8443
      local answers: mut {relay_address.Answer} = {}
      for _, a in ipairs(list) do
        answers[#answers + 1] = { address = a, family = "" }
      end
      -- A grant of an address opens it on its port or any, and no other address.
      for i, a in ipairs(list) do
        for _, grant in ipairs({ target(a, port), (target(a, port):gsub(":%d+$", ":*")) }) do
          if not relay_address.check(a, port, { grant }, NO_OWN) then
            return false, a .. " is not opened by " .. grant
          end
          if relay_address.check(a, port + 1, { target(a, port) }, NO_OWN) ~=
              relay_address.check(a, port + 1, NONE, NO_OWN) then
            return false, a .. " is opened on another port by " .. grant
          end
          Fuzz.label("granted")
          local mine = relay_address.parse(a) as {integer} -- checked: cast_refused
          for j, b in ipairs(list) do
            local theirs = relay_address.parse(b) as {integer} -- checked: cast_refused
            if j ~= i and table.concat(theirs, ",") ~= table.concat(mine, ",") then
              if relay_address.check(b, port, { grant }, NO_OWN) ~= relay_address.check(b, port, NONE, NO_OWN) then
                return false, grant .. " opens " .. b
              end
            end
          end
        end
      end
      -- Selection: every address check allows, in order, else a reason naming every one.
      local want: mut {integer} = {}
      for i, a in ipairs(list) do
        if relay_address.check(a, port, NONE, NO_OWN) then want[#want + 1] = i end
      end
      local picked, why = relay_address.permitted(answers, port, NONE, NO_OWN)
      if #want > 0 then
        if picked == nil or #picked ~= #want then
          return false, "did not keep the allowed answers"
        end
        for k, i in ipairs(want) do
          if picked[k] ~= answers[i] then
            return false, "kept answer " .. tostring(k) .. " out of order"
          end
        end
        Fuzz.label("picked")
        if #want > 1 then Fuzz.label("several") end
      elseif #list > 0 then
        if picked ~= nil then return false, "picked a refused answer" end
        for _, a in ipairs(list) do
          if not tostring(why):find(a, 1, true) then return false, "the refusal omits " .. a end
        end
        Fuzz.label("none")
      end
      return true, ""
    end,
  })
end
