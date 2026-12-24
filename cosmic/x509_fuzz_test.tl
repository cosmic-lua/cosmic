--- Fuzz properties for [`cosmic.x509`]: a certificate is decoded as what
--- it was made of, one whose content was changed is never verified, and no
--- bytes raise.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Codec = require("cosmic.codec")
local Fuzz = require("cosmic.fuzz")
local Key = require("cosmic.key")
local Test = require("cosmic.test")
local X509 = require("cosmic.x509")
local x509_fixture = require("internal.build.x509_fixture")
local Der = require("internal.cosmic.der")

Test.policy{ cpu_features = true }

--- 2030-01-01T00:00:00Z, within the fixtures' validity period.
local AT <const> = 1893456000 * 1000000000

local ATTRIBUTES <const> = { "2.5.4.3", "2.5.4.10", "2.5.4.11", "0.9.2342.19200300.100.1.25", "2.999.1", "1.39.0" }
local EXTENSIONS <const> = {
  "1.3.6.1.4.1.45724.1.1.4", "1.2.3.4", "2.5.29.999", "0.0", "2.40.127.128.16383.16384", "1.3.6.1.5.5.7.99.1",
}

-- The fields: whether it is a CA, how many attributes its subject has, two
-- fields for each (its identifier and value), then three for each
-- extension (its identifier, whether it is critical, its value).
local function gen_certificate(src: Fuzz.Source): string
  local ca = tostring(src:int(0, 1))
  local names: mut {string} = {}
  while Fuzz.more(src, #names // 2, 6) do
    names[#names + 1] = Fuzz.pick(src, ATTRIBUTES)
    names[#names + 1] = "v" .. Codec.hex(Fuzz.bytes(src, 12))
  end
  local fields: mut {string} = { ca, tostring(#names // 2) }
  for _, field in ipairs(names) do
    fields[#fields + 1] = field
  end
  -- Each at most once, in any order: an extension given twice is refused.
  local left: mut {string} = { table.unpack(EXTENSIONS) }
  while #left > 0 and Fuzz.more(src, #EXTENSIONS - #left, #EXTENSIONS) do
    fields[#fields + 1] = table.remove(left, src:int(1, #left))!
    fields[#fields + 1] = tostring(src:int(0, 1))
    fields[#fields + 1] = Fuzz.bytes(src, 200)
  end
  return Fuzz.pack(fields)
end

local function fuzz_a_certificate_is_decoded_as_it_was_made(): Fuzz.Target
  local key <const> = Key.generate("p256")
  return Fuzz.target({
    name = "x509 certificate round trip",
    gen = gen_certificate,
    requires = { "a CA", "no CA", "extensions", "no subject" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local ca, count = fields[1] == "1", math.tointeger(tonumber(fields[2]))!
      local names: mut {{string}} = {}
      for i = 1, count do
        names[i] = { fields[1 + 2 * i]!, fields[2 + 2 * i]! }
      end
      local first = 3 + 2 * count
      local extensions: mut {string} = {}
      for at = first, #fields - 2, 3 do
        extensions[#extensions + 1] = x509_fixture.extension(fields[at]!, fields[at + 1] == "1", fields[at + 2]!)
      end
      local made = x509_fixture.issue({
        name = "", serial = 1, ca = ca, key = key, subject = x509_fixture.name(names), extensions = extensions,
      })
      local cert, why = X509.decode(made.der)
      if cert == nil then return false, "not decoded: " .. tostring(why) end
      Fuzz.label(if ca then "a CA" else "no CA" end)
      if #extensions > 0 then Fuzz.label("extensions") end
      if count == 0 then Fuzz.label("no subject") end
      if cert.version ~= 3 or cert.ca ~= ca or cert.key ~= "p256" then
        return false, "another version, CA or key"
      end
      if #cert.subject ~= count then return false, "another count of attributes" end
      for i, attribute in ipairs(cert.subject) do
        if attribute.oid ~= names[i]![1] or attribute.value ~= names[i]![2] then
          return false, ("attribute %d is %s"):format(i, attribute.oid)
        end
      end
      local before = if ca then 1 else 0 end
      if #cert.extensions ~= before + #extensions then
        return false, "another count of extensions"
      end
      for i = 1, #extensions do
        local extension, at = cert.extensions[before + i]!, first + 3 * (i - 1)
        if extension.oid ~= fields[at] or extension.value ~= fields[at + 2] or
            extension.critical ~= (fields[at + 1] == "1") then
          return false, ("extension %d is %s"):format(i, extension.oid)
        end
      end
      return true, ""
    end,
  })
end

local MESSAGE <const> = "a message"

--- A certificate changed by the bytes it is made of: one element's
--- content, or the whole.
local function gen_change(src: Fuzz.Source, der: string): string
  if src:int(0, 2) == 0 then return Fuzz.mutate(src, der, 3) end
  -- Within the part that is signed, with the lengths around it put right.
  local parts = assert(Der.sequence_of(der))
  local fields = assert(Der.elements(parts[1]!.content))
  local out: mut {string} = {}
  local at = src:int(1, #fields)
  for i, field in ipairs(fields) do
    out[i] = Der.element(field.tag, if i == at then Fuzz.mutate(src, field.content, 3) else field.content end)
  end
  return Der.sequence(Der.sequence(table.unpack(out)), Der.element(parts[2]!.tag, parts[2]!.content),
    Der.element(parts[3]!.tag, parts[3]!.content))
end

--- What the three parts of `der` hold, without how their lengths are spelled:
--- AWS-LC takes BER's longer spellings around the part that is signed. The
--- whole of `der` where it has no such parts.
local function content_of(der: string): string
  local parts = Der.sequence_of(der)
  if parts == nil or #parts ~= 3 then return der end
  local out: mut {string} = {}
  for i, part in ipairs(parts) do
    out[i] = string.pack("<Bs4", part.tag, part.content)
  end
  return table.concat(out)
end

local function fuzz_a_changed_certificate_is_never_verified(): Fuzz.Target
  local chain <const> = x509_fixture.chain()
  local signature <const> = x509_fixture.signature(chain.leaf.key, MESSAGE)
  return Fuzz.target({
    name = "x509 certificate changed",
    -- The fields: the root, middle and leaf of a chain whose keys no later
    -- run has, the leaf's signature of [`MESSAGE`], which of the three was
    -- changed, and it. So the input kept shows a failure again, not its seed.
    gen = function(src: Fuzz.Source): string
      local which = Fuzz.pick(src, { "leaf", "middle", "root" })
      local der = if which == "leaf" then chain.leaf.der elseif which == "middle" then chain.middle.der else chain.root.der end
      return Fuzz.pack({ chain.root.der, chain.middle.der, chain.leaf.der, signature, which, gen_change(src, der) })
    end,
    requires = { "verified", "decoded", "not decoded" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local certs: mut {string: string} = { root = fields[1]!, middle = fields[2]!, leaf = fields[3]! }
      local signed_by_leaf, which, der = fields[4]!, fields[5]!, fields[6]!
      local cert, why = X509.decode(der)
      if cert == nil and tostring(why) == "" then return false, "a refusal with no reason" end
      local same = certs[which] == der
      Fuzz.label(if same then "verified" elseif cert ~= nil then "decoded" else "not decoded" end)
      local unchanged = content_of(certs[which]!) == content_of(der)
      certs[which] = der
      local ok, trouble = X509.verify({ certs["leaf"]!, certs["middle"]! }, {
        anchors = { certs["root"]! }, at_ns = AT, host = "leaf.example",
      })
      if ok == nil and tostring(trouble) == "" then return false, "a refusal with no reason" end
      -- An anchor is taken at the caller's word: its own signature is not
      -- checked, so a change to that alone is no matter.
      if same and ok == nil then return false, "refused as it was made: " .. tostring(trouble) end
      if ok == true and not unchanged and which ~= "root" then
        return false, "a changed " .. which .. " verified"
      end
      if same and cert == nil then return false, "not decoded as it was made: " .. tostring(why) end
      if which == "leaf" then
        local signed = X509.check_signature(der, "sha256", MESSAGE, signed_by_leaf)
        if same and not signed then return false, "the leaf's signature is refused" end
      end
      return true, ""
    end,
  })
end

--- The PEM text of `fields`: what stands before each certificate, and it.
local function pem_of(fields: {string}): string
  local parts: mut {string} = {}
  for i = 1, #fields - 1, 2 do
    parts[#parts + 1] = fields[i]! .. Der.pem("CERTIFICATE", fields[i + 1]!)
  end
  return table.concat(parts)
end

-- The fields: a changed text of certificates, then those of [`pem_of`].
local function gen_pem(src: Fuzz.Source): string
  local fields: mut {string} = {}
  while Fuzz.more(src, #fields // 2, 4) do
    fields[#fields + 1] = Fuzz.pick(src, { "", "subject=/CN=x\n", "-----BEGIN X509 CRL-----\nAAAA\n-----END X509 CRL-----\n",
      "\r\n" })
    fields[#fields + 1] = Fuzz.bytes(src, 100)
  end
  local text = pem_of(fields)
  return Fuzz.pack({ Fuzz.mutate(src, text, 4), table.unpack(fields) })
end

-- The blocks of a PEM text are read in order, whatever stands between
-- them, and a changed text raises nothing.
local function fuzz_a_pem_chain_is_read_back(): Fuzz.Target
  return Fuzz.target({
    name = "x509 pem chain",
    gen = gen_pem,
    requires = { "certificates", "none", "bad base64", "no block" },
    check = function(input: string): boolean, string
      local fields: mut {string} = { table.unpack(Fuzz.unpack(input)) }
      local changed = table.remove(fields, 1)!
      local found, why = X509.pem_chain(pem_of(fields))
      local count = #fields // 2
      Fuzz.label(if count > 0 then "certificates" else "none" end)
      if found == nil then
        if count > 0 then return false, "not read: " .. tostring(why) end
      elseif #found ~= count then
        return false, "another count of certificates"
      end
      for i, der in ipairs(found or {}) do
        if der ~= fields[2 * i] then return false, ("certificate %d differs"):format(i) end
      end
      local read, bad = X509.pem_chain(changed)
      if read == nil then
        Fuzz.label(if tostring(bad):find("base64", 1, true) ~= nil then "bad base64" else "no block" end)
      end
      return true, ""
    end,
  })
end
