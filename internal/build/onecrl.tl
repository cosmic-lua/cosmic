--- Certificates revoked by Mozilla through OneCRL ([`vendor/onecrl/onecrl.json`], a snapshot of Mozilla's remote
--- settings feed). These are intermediates of still-trusted CAs, identified either by issuer and serial number, or by
--- subject and public key so that every certificate with that name and key (including cross-signed copies) is
--- matched. Each entry is one row in the shipped `ca_revoked` table. [`core/trust.c`] reads `ca_revoked` during chain
--- verification and rejects any chain containing a revoked certificate.
---
--- The writer populates `ca_revoked` only in cosmic's own projection, just like the CA roots
--- ([`internal.build.roots`]). `carried` copies the table into the tool, and `cosmic build` copies it into every
--- executable.
---
--- A binary rejects the certificates listed in the snapshot it was built from. `cosmic refresh` writes a copy of that
--- binary, or of cosmic itself, with the latest state from the feed, just as it does for Mozilla's latest roots. The
--- vendored snapshot in vendor/onecrl is updated for a pull request by running `bin/vendor onecrl`.
---
--- `cosmic pack --refresh` verifies the fetched changeset with [`onecrl.check`] before reading it. A file passed with
--- `--onecrl` belongs to the caller and is read as is. Verification checks `metadata.signature` as Firefox does: a
--- P-384 content signature under a certificate chain anchored at Mozilla's content-signing root ([`onecrl.root`]).
---
--- `bin/vendor onecrl` (internal/build/vendor.tl, which runs standalone and cannot require this module) fetches the
--- snapshot and the certificate chain named by its signature ([`vendor/onecrl/onecrl.chain`]) without verifying
--- either. The test in internal/build/onecrl_test.tl verifies the snapshot against that chain the same way
--- `cosmic pack --refresh` does, so an unverified snapshot fails before it lands.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local X509 = require("cosmic.x509")
local bind = require("internal.build.bind")

local record onecrl
  --- A single certificate revoked by OneCRL.
  record Entry
    --- "serial": `name` is the issuer's DER Name and `value` is the serial number's bytes as encoded in the
    --- certificate. "key": `name` is the subject's DER Name and `value` is the SHA-256 of its SubjectPublicKeyInfo's
    --- DER.
    kind: string
    name: string
    value: string
  end

  --- Mozilla's content-signing root as PEM; see its definition below.
  root: string
  --- The name a OneCRL signer's certificate holds.
  signer: string
  --- The URL prefix a signer's chain is fetched under.
  chains: string

  --- Options for [`onecrl.check`].
  record CheckOptions
    --- Time at which the signer's chain must be valid, in nanoseconds since the epoch. Defaults to now.
    at_ns?: integer
    --- Root certificate as PEM that the chain must end at. Defaults to [`onecrl.root`]. Tests pass their own.
    root?: string
  end
end

--- Path to the OneCRL snapshot in cosmic's tree.
local snapshot <const> = "vendor/onecrl/onecrl.json"

--- Returns the snapshot path under `root` that [`onecrl.fill`] reads.
function onecrl.source(root: string): string
  return root .. "/" .. snapshot
end

--- Returns the type name of `value` for error messages: `integer` or `float` for a number, otherwise its type.
local function kind_of(value: any): string
  if value is number then return math.type(value) or "number" end
  return type(value)
end

--- Returns the string `change` holds under `name`, or nil if absent. If `name` holds a non-string value, returns nil
--- and an error message (the feed may omit the field, not mistype it).
local function text_field(change: {string: Json.Value}, name: string, at: integer): string?, string
  local value = change[name]
  if value == nil or rawequal(value, Json.null) then
    return nil, ""
  elseif value is string then
    return value, ""
  end
  return nil, ("not a OneCRL changeset: $.changes[%d].%s: want string, got %s"):format(at, name,
    kind_of(value))
end

--- Returns `text` decoded from base64, or nil if `text` is nil, empty, or invalid base64.
local function bytes(text: string?): string?
  if text == nil or text == "" then
    return nil
  end
  local decoded, _ = Codec.unbase64(text)
  if decoded == nil or decoded == "" then
    return nil
  end
  return decoded
end

--- Returns the changeset's top-level `timestamp` from `text` as a digit string, regardless of member order. Returns
--- nil if `text` is not a JSON object or has no integer `timestamp`. internal/build/vendor.tl reads it the same way
--- ([`Vendor.feed_timestamp`]); it runs standalone and cannot require this module.
function onecrl.timestamp(text: string): string?
  local feed, _ = Json.decode_object(text)
  if feed == nil then
    return nil
  end
  local timestamp = feed["timestamp"]
  if timestamp is integer and timestamp >= 0 then
    return tostring(timestamp)
  end
  return nil
end

--- Returns every certificate revoked by the changeset `text`, in order. Each entry specifies either an issuer and
--- serial number, or a subject and public key hash. Changes with `enabled: false` or `deleted: true` (tombstones,
--- which are excluded from [`onecrl.signed_message`]) are skipped. Returns nil and an error message if `text` is not
--- a valid changeset or a change lacks a complete pair.
function onecrl.parse(text: string): {onecrl.Entry}?, string
  -- Read as JSON values, not through [`cosmic.shape`]: a boot loads this module and has no build to resolve a
  -- [`Shape.record_of`].
  local decoded, trouble = Json.decode(text)
  local feed, why = Json.to_object(decoded)
  if feed == nil then
    return nil, "not a OneCRL changeset: " .. tostring(if decoded == nil then trouble else why end)
  end
  local changes, changes_why = Json.to_array(feed["changes"])
  if changes == nil then
    return nil, "not a OneCRL changeset: $.changes: " .. tostring(changes_why)
  end
  local found: mut {onecrl.Entry} = {}
  for i, value in ipairs(changes) do
    local change, change_why = Json.to_object(value)
    if change == nil then
      return nil, ("not a OneCRL changeset: $.changes[%d]: %s"):format(i - 1, change_why)
    end
    if change["deleted"] ~= true then
      local enabled = change["enabled"]
      if enabled ~= nil and not rawequal(enabled, Json.null) and not (enabled is boolean) then
        return nil, ("not a OneCRL changeset: $.changes[%d].enabled: want boolean, got %s"):format(i - 1,
          kind_of(enabled))
      end
      local names: mut {string: string} = {}
      for _, name in ipairs({ "issuerName", "serialNumber", "subject", "pubKeyHash" }) do
        local got, why_not = text_field(change, name, i - 1)
        if why_not ~= "" then
          return nil, why_not
        end
        if got ~= nil then
          names[name] = got
        end
      end
      if enabled ~= false then
        local issuer, serial = bytes(names["issuerName"]), bytes(names["serialNumber"])
        local subject, hash = bytes(names["subject"]), bytes(names["pubKeyHash"])
        if issuer ~= nil and serial ~= nil then
          found[#found + 1] = { kind = "serial", name = issuer, value = serial }
        elseif subject ~= nil and hash ~= nil and #hash == 32 then
          found[#found + 1] = { kind = "key", name = subject, value = hash }
        else
          return nil, ("change %d names neither an issuer and a serial number nor a subject " ..
            "and a key's SHA-256, in base64"):format(i)
        end
      end
    end
  end
  return found, ""
end

--- Mozilla's content-signing root, root-ca-production-amo, as PEM: the
--- one anchor a content signature's chain may end at, as Firefox pins
--- it (security/manager/ssl/RemoteSecuritySettings and its
--- content-signature root hash). Its DER's SHA-256 is
--- c8a80e9afaef4e219b6fb5d7a71d0f101223bac5001ac28f9b0d43dc59a106db.
onecrl.root = [[
-----BEGIN CERTIFICATE-----
MIIGZTCCBE2gAwIBAgIBATANBgkqhkiG9w0BAQwFADB9MQswCQYDVQQGEwJVUzEc
MBoGA1UEChMTTW96aWxsYSBDb3Jwb3JhdGlvbjEvMC0GA1UECxMmTW96aWxsYSBB
TU8gUHJvZHVjdGlvbiBTaWduaW5nIFNlcnZpY2UxHzAdBgNVBAMTFnJvb3QtY2Et
cHJvZHVjdGlvbi1hbW8wIhgPMjAyNDAyMDEwMDAwMDBaGA8yMjAwMTIwMzAwMDAw
MFowfTELMAkGA1UEBhMCVVMxHDAaBgNVBAoTE01vemlsbGEgQ29ycG9yYXRpb24x
LzAtBgNVBAsTJk1vemlsbGEgQU1PIFByb2R1Y3Rpb24gU2lnbmluZyBTZXJ2aWNl
MR8wHQYDVQQDExZyb290LWNhLXByb2R1Y3Rpb24tYW1vMIICIDANBgkqhkiG9w0B
AQEFAAOCAg0AMIICCAKCAgEAtLth11268Mt+vjD3in+Y4KAEjHzDc+5iVgXnCYL5
U3+IRyWy8zD7CFGrsyPRhKS3x3WesM0shTm+ADPg9ZsQFobmSdzAwCTn9wdUbOkK
Kx65fKqpTbTxqnqZ6TSXC6OybEqqhNzVJu9jIKiB0YE0bKlLPuyyDxnu9utlPjf0
9Cz2FS3uK2dkQx6GmYWGO2vfuPZhziP4NmBQfvcmYxPl3aZU9pAYAOD/HW+4uyNL
SIuG9AdDesvTIS/gkWScsXRXtsAcpCV9eC7IXirDNWsx42Tuekija1vFQCUy5KUc
QprIk69PH5z8gypmnmdAbbLoInHYqXGaV64iBprGWyNdqucrsI0hC3ZA1elGo6Np
/tsLObl6z9+Nl+9VoloQv3ReXc9SyrYwXZlJMWkDDj/7obVxCga2aNaLpw0UMdY+
/kpEOARMIwd0hLa+1w1hjnDiJKCWVjwAnwSwtzyQgVo0wMgZbndAuZ9wsva3oAAJ
ziKiNbdehlNpWkYe3pSe4D0TYEIMC13mXBccOsL8ohHJgozhEOjzPFEI7YTrCpbM
zIZSsL48jhg6M7ZKkgcv7/gLMezltkO65VXymqy9JkRGXUjH6Mt804LTFQjNL4TZ
es3L3+RzTaKaBHYOcrl6NnIWdadSfqvOm9BuciUTHk9vojlWNhEN+7R66lFEZ3As
uLsCAQOjge0wgeowDAYDVR0TBAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwFgYDVR0l
AQH/BAwwCgYIKwYBBQUHAwMwHQYDVR0OBBYEFLO86lh0q+FueCqyq5wjHqhjLJe3
MIGSBgNVHSMEgYowgYehgYGkfzB9MQswCQYDVQQGEwJVUzEcMBoGA1UEChMTTW96
aWxsYSBDb3Jwb3JhdGlvbjEvMC0GA1UECxMmTW96aWxsYSBBTU8gUHJvZHVjdGlv
biBTaWduaW5nIFNlcnZpY2UxHzAdBgNVBAMTFnJvb3QtY2EtcHJvZHVjdGlvbi1h
bW+CAQEwDQYJKoZIhvcNAQEMBQADggIBAAAJuN23qDiyAZ8y9DhqTfIfdYBXC7jg
f7p5DNCj6mcfLxCMLuSvLljYWm0IfHYs5W0lnQgm8+N0m3SAjQd18AzWfXNklFjZ
1EcP8MRU/keFEk9SmeHZhP916jQfqQvB45w4QwPcJG0nPkWsYzceqD3uL5g2g4Jg
gk+WYWmtE4eeM2BX6cT0itMErYKWei3SF09TdrCX+XpHMixg4nnDdsGe9wxc8F/o
diQ48f/7AZo06moMyZvIH4PPcVt0osAU18fLO0RrVJkupMraxbM1XXL1UwJlyV+p
kvJutX2xBB1f1BA3xPl3NlQneaLIm3JFsw0r7t0z0n1shC6xCi4+t3Fh6Z38CnbS
WwAe5rA2OCQYMjsehxRK9BhmDCG8U65GVd9t8nV4iEJFTrjntBDEFtVD5s4Qnlyv
OUrWd2du4dLCs+WW2E6+R7jZtrsIqFD6qwCLqcgBgC9CM9UgHeUBOixmZLBKCNDE
N1sRkmcVwXcCl5btdgVVq74Mgsd38xsmYuFoMi6nbDLllm6T2ql8LZExyX2i/vo0
pxhEVRaFwj1J1r3TRNXksjdqFcgpNCMf2FRbjDGtVLXRVG0DCCGRayigKgdH78qM
HpdXrbaTDFsfMLTAMnGFnqOZMuMobNJS5M6/vqdepoC8L7xmI5dQgW8YGyymr8DP
gchMof0tylgn
-----END CERTIFICATE-----
]]

--- The name a OneCRL signer's certificate holds in its subjectAltName.
onecrl.signer = "onecrl.content-signature.mozilla.org"

--- Allowed URL prefix for fetching a content signature's `x5u` chain: Mozilla's content-signature CDN, not an
--- arbitrary host named by a changeset.
onecrl.chains = "https://content-signature-2.cdn.mozilla.net/"

--- Returns `text` with every character above U+007E escaped as lowercase `\uxxxx` (or a surrogate pair above U+FFFF),
--- matching Firefox's canonical JSON. Only strings contain such characters in JSON text, and `text` is UTF-8
--- throughout ([`Json.decode`] refuses lone surrogates).
local function ascii_escaped(text: string): string
  return (text:gsub("[\127\194-\244][\128-\191]*", function(char: string): string
    local code = assert(utf8.codepoint(char))
    if code <= 0xffff then
      return ("\\u%04x"):format(code)
    end
    local v = code - 0x10000
    return ("\\u%04x\\u%04x"):format(0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff))
  end))
end

--- Returns the bytes signed by the content signature of changeset `text`. The message is `Content-Signature:`
--- followed by a NUL byte and the canonical JSON of an object with two fields: `data` (the non-deleted changes sorted
--- by `id`) and `last_modified` (the timestamp as a string). Canonical JSON matches Firefox's format: sorted keys, no
--- whitespace, and every character above U+007E escaped as lowercase `\uxxxx`. Returns nil and an error message if
--- `text` is not a valid changeset, or if a change has no string `id` or a duplicate `id`.
function onecrl.signed_message(text: string): string?, string
  local decoded, trouble = Json.decode(text, { null_value = Json.null })
  local feed, why = Json.to_object(decoded)
  if feed == nil then
    return nil, "not a OneCRL changeset: " .. tostring(if decoded == nil then trouble else why end)
  end
  local timestamp = feed["timestamp"]
  if not (timestamp is integer) or timestamp < 0 then
    return nil, "not a OneCRL changeset: $.timestamp: want a whole number of 0 or more"
  end
  local changes, changes_why = Json.to_array(feed["changes"])
  if changes == nil then
    return nil, "not a OneCRL changeset: $.changes: " .. tostring(changes_why)
  end
  local by_id: mut {string: Json.Value} = {}
  local ids: mut {string} = {}
  for i, value in ipairs(changes) do
    local change = Json.object_of(value)
    local id = if change == nil then nil else Json.string_of(change["id"]) end
    if change == nil or id == nil then
      return nil, ("not a OneCRL changeset: $.changes[%d].id: want string"):format(i - 1)
    end
    if id:find("[\128-\255]") ~= nil then
      return nil, ("not a OneCRL changeset: $.changes[%d].id: not ASCII"):format(i - 1)
    end
    if by_id[id] ~= nil then
      return nil, ("not a OneCRL changeset: $.changes[%d].id: %s is named twice"):format(i - 1, Json.quote(id))
    end
    if change["deleted"] ~= true then
      by_id[id] = value
      ids[#ids + 1] = id
    end
  end
  -- Every id is ASCII, so byte order is UTF-16 order, as Firefox sorts them.
  table.sort(ids)
  local data: mut {Json.Value} = {}
  for _, id in ipairs(ids) do
    local value = by_id[id]
    assert(value ~= nil)
    data[#data + 1] = value
  end
  local encoded, encode_trouble = Json.encode({ data = Json.array(data), last_modified = tostring(timestamp) })
  if encoded == nil then
    return nil, "not a OneCRL changeset: " .. tostring(encode_trouble)
  end
  local canonical, canonical_trouble = Json.canonical(encoded)
  if canonical == nil then
    return nil, "not a OneCRL changeset: " .. tostring(canonical_trouble)
  end
  return "Content-Signature:\0" .. ascii_escaped(canonical), ""
end

--- Returns the `metadata.signature` of changeset `text`, containing its `x5u` and raw signature bytes. Returns nil
--- and an error message if `text` has no signature with mode p384ecdsa.
local function signature_of(text: string): {string: string}?, string
  local feed, _ = Json.decode_object(text)
  local metadata = if feed == nil then nil else Json.object_of(feed["metadata"]) end
  local signature = if metadata == nil then nil else Json.object_of(metadata["signature"]) end
  if signature == nil then
    return nil, "the changeset has no metadata.signature"
  end
  if Json.string_of(signature["mode"]) ~= "p384ecdsa" then
    return nil, "metadata.signature.mode is not p384ecdsa"
  end
  local x5u, encoded = Json.string_of(signature["x5u"]), Json.string_of(signature["signature"])
  if x5u == nil or encoded == nil then
    return nil, "metadata.signature is missing x5u or signature"
  end
  local raw, _ = Codec.unbase64url((encoded:gsub("=+$", "")))
  if raw == nil or #raw ~= 96 then
    return nil, "metadata.signature.signature is not 96 bytes of base64url (R and S of P-384)"
  end
  return { x5u = x5u, raw = raw }, ""
end

--- Returns the signer chain URL (`metadata.signature.x5u`) from changeset `text`. Returns nil and an error message if
--- `metadata.signature.x5u` is missing, is not under Mozilla's content-signature CDN ([`onecrl.chains`]), or has a
--- path containing characters other than letters, digits, `-`, `_`, `.` and `/`, or any `.` or `..` segment.
function onecrl.chain_url(text: string): string?, string
  local signature, why = signature_of(text)
  if signature == nil then
    return nil, why
  end
  local x5u = assert(signature["x5u"])
  local rest = x5u:sub(#onecrl.chains + 1)
  if x5u:sub(1, #onecrl.chains) ~= onecrl.chains or rest:match("^[%w%-_./]+$") == nil or
      ("/" .. rest .. "/"):find("/%.%.?/") ~= nil then
    return nil, "metadata.signature.x5u is not under " .. onecrl.chains .. ": " .. x5u
  end
  return x5u, ""
end

--- Returns true if changeset `text` is signed as Firefox requires, or nil and a [`Failure`] describing what failed.
--- `metadata.signature` must be a P-384 ECDSA signature over the SHA-384 of [`onecrl.signed_message`], verified with
--- the first certificate in `chain_pem` (the PEM served at `x5u`). That certificate must chain to `opts.root` at
--- `opts.at_ns`, contain [`onecrl.signer`] in its subjectAltName, and be for code signing.
---
---     local ok, why = onecrl.check(text, assert(fetch(assert(onecrl.chain_url(text)))))
function onecrl.check(text: string, chain_pem: string, opts?: onecrl.CheckOptions): (true) | (nil, Failure)
  local o: onecrl.CheckOptions = opts or {}
  local signature, signature_why = signature_of(text)
  if signature == nil then
    return nil, Failure.new("onecrl: " .. signature_why)
  end
  local message, message_why = onecrl.signed_message(text)
  if message == nil then
    return nil, Failure.new("onecrl: " .. message_why)
  end
  local roots, roots_why = X509.pem_chain(o.root or onecrl.root)
  if roots == nil then
    return nil, Failure.new("onecrl: the root: " .. tostring(roots_why))
  end
  local chain, chain_why = X509.pem_chain(chain_pem)
  if chain == nil then
    return nil, Failure.new("onecrl: the signer's chain: " .. tostring(chain_why))
  end
  if #chain > 16 then
    return nil, Failure.new(("onecrl: the signer's chain is longer than 16: it has %d certificates"):format(#chain))
  end
  local verified, verify_why = X509.verify(chain, { anchors = { assert(roots[1]) }, at_ns = o.at_ns,
    host = onecrl.signer, code_signing = true })
  if not verified then
    return nil, Failure.new("onecrl: the signer's chain: " .. tostring(verify_why))
  end
  local der, der_why = X509.ecdsa_der(assert(signature["raw"]))
  if der == nil then
    return nil, Failure.new("onecrl: " .. tostring(der_why))
  end
  if not X509.check_signature(assert(chain[1]), "sha384", message, der) then
    return nil, Failure.new("onecrl: metadata.signature does not verify under the signer's key")
  end
  return true
end

--- Returns the hex-encoded SHA-256 of [`onecrl.root`]'s DER.
function onecrl.root_sha256(): string
  local roots = assert(X509.pem_chain(onecrl.root))
  return Hash.hex_sha256(assert(roots[1]))
end

--- Writes `found` into the `ca_revoked` table of database `db` under `qualifier` (the table must be empty). Writes
--- one row per distinct entry, ordered by bytes, so the same entries produce the same table. `cosmic pack --refresh`
--- also uses this to write a fetched snapshot.
function onecrl.put(db: Sqlite.Handle, qualifier: string, found: {onecrl.Entry}): boolean, string
  -- SQLite orders and dedupes them: the checker types no `table.sort` call.
  local made, made_trouble = db:run("CREATE TEMP TABLE onecrl_put (kind TEXT, name BLOB, value BLOB)", {})
  if not made then
    return false, tostring(made_trouble)
  end
  for _, one in ipairs(found) do
    local put, put_trouble = db:run(
      "INSERT INTO temp.onecrl_put (kind, name, value) VALUES (?1, ?2, ?3)",
      { bind.text(one.kind), bind.blob(one.name), bind.blob(one.value) })
    if not put then
      return false, tostring(put_trouble)
    end
  end
  for _, sql in ipairs({
      "INSERT INTO " .. qualifier .. "ca_revoked (kind, name, value) SELECT DISTINCT kind, name, value " ..
        "FROM temp.onecrl_put ORDER BY kind, name, value",
      "DROP TABLE temp.onecrl_put",
  }) do
    local done, trouble = db:run(sql, {})
    if not done then
      return false, tostring(trouble)
    end
  end
  return true, ""
end

--- Writes the snapshot under `root` into the `ca_revoked` table of database `db` under `qualifier` (for example,
--- `"out."`). Does nothing if the tree has no snapshot.
function onecrl.fill(db: Sqlite.Handle, root: string, qualifier: string): boolean, string
  local path = root .. "/" .. snapshot
  local exists_status, trouble = Fs.status(path)
  if exists_status == nil then
    return false, tostring(trouble)
  end
  local exists = exists_status.exists
  if not exists then
    return true, ""
  end
  local text, read_trouble = Fs.read(path)
  if text == nil then
    return false, tostring(read_trouble)
  end
  local found, parse_trouble = onecrl.parse(text)
  if found == nil then
    return false, path .. ": " .. parse_trouble
  end
  return onecrl.put(db, qualifier, found)
end

return onecrl
