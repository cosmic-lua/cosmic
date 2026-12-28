--- CA root certificates trusted by a cosmic binary. The shipped `ca_roots` table holds one row per certificate that
--- Mozilla's root store ([`vendor/cacert/certdata.txt`], NSS's certdata.txt) trusts to issue server certificates.
--- Each row stores the certificate's DER bytes keyed by its SHA-256 digest, the store's label, and `distrust_after`:
--- Mozilla does not trust a server certificate that the root issued after that date, but still trusts earlier ones.
--- [`core/trust.c`] enforces `distrust_after` when verifying a chain. This module also parses PEM bundles (curl's
--- cacert.pem, or a file given to `cosmic pack --cacert`), which have no `distrust_after` date.
---
--- The database stores the bundle once as DER for all cores in the artifact, rather than repeating PEM text in each
--- core. [`core/trust.c`] reads `ca_roots` from the binary's own database on the first request that needs it and
--- passes the parsed certificates to AWS-LC for every TLS and proxy connection. A project database is searched before
--- the binary's database, but it never adds a root.
---
--- The writer populates `ca_roots` only in cosmic's own projection, just like the bill of materials
--- ([`internal.build.bom`]). `carried` copies it into the tool, and `cosmic build` copies it into every executable.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local bind = require("internal.build.bind")

local record roots
  --- One certificate of the bundle.
  record Root
    label: string
    der: string
    --- `YYYYMMDDHHMMSS`, in UTC: a server certificate this root issued
    --- with a later notBefore is not trusted. "" when there is none.
    distrust_after: string
  end
end

--- Where cosmic's own tree keeps the bundle.
local bundle <const> = "vendor/cacert/certdata.txt"

--- Returns the bundle path that [`roots.fill`] reads for the tree at `root`.
function roots.source(root: string): string
  return root .. "/" .. bundle
end

--- Parses all certificates from `pem` in order, using the line above each `====` underline as its label (empty if
--- none is given). Returns nil and an error message if a certificate block is unclosed or its body is not valid
--- base64.
local function parse_pem(pem: string): {roots.Root}?, string
  local found: mut {roots.Root} = {}
  local label = ""
  local previous = ""
  local body: mut {string}? = nil
  local number = 0
  for line in String.lines((pem:gsub("\r\n", "\n"))) do
    number = number + 1
    if body ~= nil then
      if line == "-----END CERTIFICATE-----" then
        local der, why = Codec.unbase64(table.concat(body))
        if der == nil then
          return nil, "line " .. tostring(number) .. ": the certificate above is not base64: " .. tostring(why)
        end
        if der == "" then
          return nil, "line " .. tostring(number) .. ": the certificate above is empty"
        end
        found[#found + 1] = { label = label, der = der, distrust_after = "" }
        body = nil
        label = ""
      elseif line:find("-----", 1, true) then
        return nil, "line " .. tostring(number) .. ": a certificate is not closed before " .. line
      else
        body[#body + 1] = line
      end
    elseif line == "-----BEGIN CERTIFICATE-----" then
      body = {}
    elseif line:match("^=+$") ~= nil and previous ~= "" then
      label = previous
    end
    previous = line
  end
  if body ~= nil then
    return nil, "the last certificate is not closed"
  end
  return found, ""
end

--- Decodes `MULTILINE_OCTAL` lines (`\060\202...`) into bytes, or returns nil if any line contains other characters.
local function octal(lines: {string}): string?
  local bytes: mut {string} = {}
  for _, line in ipairs(lines) do
    if line:find("^[\\0-7]*$") == nil then
      return nil
    end
    for digits in line:gmatch("\\([0-7][0-7][0-7])") do
      bytes[#bytes + 1] = string.char(math.tointeger(tonumber(digits, 8)) or 0)
    end
  end
  return table.concat(bytes)
end

--- One object from certdata.txt, mapping attribute names to values. A `MULTILINE_OCTAL` attribute holds its decoded
--- bytes; any other holds the text after its type (`CKO_CERTIFICATE`, `"a label"`, `CK_FALSE`).
local type Object = mut {string:string}

--- Converts a `CKA_NSS_SERVER_DISTRUST_AFTER` value to [`Root.distrust_after`]. Accepts an ASN.1 UTCTime
--- `YYMMDDHHMMSSZ` (years 50 and up map to 19YY per RFC 5280 4.1.2.5.1), or returns "" for nil or `CK_FALSE`. Returns
--- nil for any other value.
local function distrust_after(value: string?): string?
  if value == nil or value == "CK_FALSE" then
    return ""
  end
  local year, rest = value:match("^(%d%d)(%d%d%d%d%d%d%d%d%d%d)Z$")
  if year == nil or rest == nil then
    return nil
  end
  local century = "20"
  if (math.tointeger(tonumber(year)) or 0) >= 50 then
    century = "19"
  end
  return century .. year .. rest
end

--- Parses the roots that NSS's certdata.txt trusts to issue server certificates, in file order, each with its label
--- and server distrust date. A certificate is trusted if a trust object with the same issuer and serial number sets
--- `CKA_TRUST_SERVER_AUTH` to `CKT_NSS_TRUSTED_DELEGATOR`. Returns nil and an error message on an invalid object or
--- value, or a trusted root with no certificate.
local function parse_certdata(text: string): {roots.Root}?, string
  local objects: mut {Object} = {}
  local object: Object = {}
  local name = ""
  local value_lines: mut {string}? = nil
  local number = 0
  local begun = false
  for line in String.lines((text:gsub("\r\n", "\n"))) do
    number = number + 1
    local open = value_lines
    if open ~= nil then
      if line == "END" then
        local bytes = octal(open)
        if bytes == nil then
          return nil, "line " .. tostring(number) .. ": " .. name .. " is not valid octal"
        end
        object[name] = bytes
        value_lines = nil
      else
        open[#open + 1] = line
      end
    elseif line == "BEGINDATA" then
      begun = true
    elseif begun and line ~= "" and line:sub(1, 1) ~= "#" then
      local attribute, kind, rest = line:match("^(CKA_[%w_]+) ([%w_]+)%s*(.*)$")
      if attribute == nil or kind == nil or rest == nil then
        return nil, "line " .. tostring(number) .. ": not an attribute: " .. line:sub(1, 80)
      end
      if attribute == "CKA_CLASS" then
        object = {}
        objects[#objects + 1] = object
      end
      if kind == "MULTILINE_OCTAL" then
        name = attribute
        value_lines = {}
      elseif kind == "UTF8" then
        object[attribute] = rest:match('^"(.*)"$') or rest
      else
        object[attribute] = rest
      end
    end
  end
  if value_lines ~= nil then
    return nil, name .. " is not closed by END"
  end
  if not begun then
    return nil, "missing BEGINDATA"
  end
  local trusted: mut {string:boolean} = {}
  for _, one in ipairs(objects) do
    if one["CKA_CLASS"] == "CKO_NSS_TRUST" and one["CKA_TRUST_SERVER_AUTH"] == "CKT_NSS_TRUSTED_DELEGATOR" then
      trusted[(one["CKA_ISSUER"] or "") .. "\0" .. (one["CKA_SERIAL_NUMBER"] or "")] = true
    end
  end
  local found: mut {roots.Root} = {}
  for _, one in ipairs(objects) do
    local key = (one["CKA_ISSUER"] or "") .. "\0" .. (one["CKA_SERIAL_NUMBER"] or "")
    if one["CKA_CLASS"] == "CKO_CERTIFICATE" and trusted[key] == true then
      local label = one["CKA_LABEL"] or ""
      local der = one["CKA_VALUE"]
      if der == nil or der == "" then
        return nil, label .. ": a trusted root with no certificate"
      end
      local after = distrust_after(one["CKA_NSS_SERVER_DISTRUST_AFTER"])
      if after == nil then
        return nil, label .. ": server distrust date is not a UTCTime"
      end
      trusted[key] = false
      found[#found + 1] = { label = label, der = der, distrust_after = after }
    end
  end
  for _, unmet in pairs(trusted) do
    if unmet then
      return nil, "a server trust matches no certificate in the file"
    end
  end
  return found, ""
end

--- Parses all roots from `text`. If `text` contains a `BEGINDATA` line, parses it as NSS's certdata.txt (returning
--- only roots trusted to issue server certificates, with their distrust dates). Otherwise, parses it as a PEM bundle
--- (returning every certificate, with no distrust date). Returns nil and an error message if parsing fails.
function roots.parse(text: string): {roots.Root}?, string
  if text:find("\nBEGINDATA\r?\n") ~= nil then
    return parse_certdata(text)
  end
  return parse_pem(text)
end

--- Writes `found` into the empty `ca_roots` table in `db` under `qualifier`, inserting one row per distinct
--- certificate in digest order. Because `ca_roots` is a rowid table, insertion order determines the database file's
--- bytes. `cosmic pack --refresh` also writes fetched bundles through this function so the same roots produce
--- identical tables.
function roots.put(db: Sqlite.Handle, qualifier: string, found: {roots.Root}): boolean, string
  local by_digest: mut {string:roots.Root} = {}
  local digests: mut {string} = {}
  for _, one in ipairs(found) do
    local digest = Hash.sha256(one.der)
    if by_digest[digest] == nil then
      by_digest[digest] = one
      digests[#digests + 1] = digest
    end
  end
  table.sort(digests)
  for _, digest in ipairs(digests) do
    local one = assert(by_digest[digest])
    local put, put_trouble = db:run(
      "INSERT INTO " .. qualifier .. "ca_roots (sha256, label, der, distrust_after) VALUES (?1, ?2, ?3, ?4)",
      { bind.blob(digest), bind.text(one.label), bind.blob(one.der), bind.text(one.distrust_after) })
    if not put then
      return false, tostring(put_trouble)
    end
  end
  return true, ""
end

--- Writes the CA bundle under `root` into the `ca_roots` table in `db` under `qualifier` (for example `"out."`). Does
--- nothing if the tree has no bundle. Fails if the bundle contains no certificates, so a binary never ships trusting
--- nothing by accident. Also fails, naming the root, if the TLS stack cannot parse a root
--- ([`Http.check_certificate`]): [`core/trust.c`] would drop that root on load, leaving the binary trusting fewer
--- roots than the tree declares. `cosmic pack --refresh` omits unparseable roots from fetched bundles, and cosmic's
--- own tree contains none.
function roots.fill(db: Sqlite.Handle, root: string, qualifier: string): boolean, string
  local path = root .. "/" .. bundle
  local exists_status, trouble = Fs.status(path)
  if exists_status == nil then
    return false, tostring(trouble)
  end
  local exists = exists_status.exists
  if not exists then
    return true, ""
  end
  local pem, read_trouble = Fs.read(path)
  if pem == nil then
    return false, tostring(read_trouble)
  end
  local found, parse_trouble = roots.parse(pem)
  if found == nil then
    return false, path .. ": " .. parse_trouble
  end
  if #found == 0 then
    return false, path .. ": contains no certificates"
  end
  for i, one in ipairs(found) do
    local readable, why = Http.check_certificate(one.der)
    if not readable then
      return false, ("%s: certificate %d (%s) is unreadable by the TLS stack: %s"):format(
        path, i, if one.label ~= "" then one.label else "unlabelled" end, tostring(why))
    end
  end
  return roots.put(db, qualifier, found)
end

return roots
