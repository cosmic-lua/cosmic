--- Reads and writes a [`Sandbox.Policy`] as JSON text. [`PolicyJson.decode`] parses strictly and refuses unknown
--- keys, wrong types, or letters outside "rwxcu", naming the field by its path. [`PolicyJson.encode`] writes a merged
--- policy as canonical JSON, producing the same text for the same policy and writing `set_env` values as digests.
---
--- This module is separate from [`cosmic.sandbox`], which handles policy data and merging. That way, a program that
--- only runs a child under a policy does not carry a JSON reader and schema checker.
---
---     local PolicyJson = require("cosmic.policy")
---     local Sandbox = require("cosmic.sandbox")
---
---     local policy = assert(PolicyJson.decode('{"grants":[{"path":"data","letters":"r"}],"setup":{"tmp":true}}'))
---     print(Sandbox.paths(policy)[1]!.path, policy.setup!.tmp) -- data  true

local FieldPath = require("internal.cosmic.field_path")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")
local Shape = require("cosmic.shape")

local record PolicyJson
end

--- How [`PolicyJson.encode`] writes each field of a policy's `setup` ([`Sandbox.Setup`]):
--- - "digest" writes values as SHA-256 digests (`set_env`, whose values may be secrets, and their digests).
--- - "checked" writes the field with the digest the file must still match (`database`). Encode checks that digest
---   itself.
--- - "plain" writes the field as it is.
---
--- Encode raises on any unlisted field, so a new field that may hold a secret is written only once classified here.
--- Read through [`PolicyJson.setup_written`] so no caller can change it.
local SETUP_WRITTEN <const>: {string:string} = {
  set_env = "digest", set_env_digests = "digest", database = "checked", tmp = "plain", user = "plain",
  group = "plain", whole = "plain", mark = "plain",
}

--- Returns how [`PolicyJson.encode`] writes the setup field `name` ("digest", "checked" or "plain"), or nil if encode
--- raises on it.
function PolicyJson.setup_written(name: string): string?
  return SETUP_WRITTEN[name]
end

--- Returns the setup field names that [`PolicyJson.encode`] can write, in byte order.
function PolicyJson.setup_fields(): {string}
  local names: mut {string} = {}
  for name in pairs(SETUP_WRITTEN) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- Strict schema for a JSON policy. Decoding fails on the first invalid field in byte order. The JSON must include a
--- database digest, which [`Sandbox.Policy`] may omit. That digest is checked only after the whole shape passes, so
--- any field error is reported before a missing digest.
local POLICY <const>: Shape.Typed<Sandbox.Policy> = Shape.record_of("cosmic.sandbox.Policy"):strict()

local DATABASE <const> = FieldPath.field(FieldPath.field(FieldPath.root, "setup"), "database")

--- Decodes `json` into a [`Sandbox.Policy`]. Decoding is strict and refuses unknown keys, wrong types, unknown
--- `isolate` or promise values, unknown profiles, and grant `letters` not in "rwxcu" order with each letter once.
--- Errors name the failing field by its 0-based path for both shape errors
--- (`$.limits.open_files: want integer, got string`) and content errors (`$.grants[0].letters: ...`).
---
--- A hand-built [`Sandbox.Policy`] is validated by [`Sandbox.union`] instead, which accepts letters in any order and
--- normalizes them to "rwxcu".
---
--- A `database` must be `{"path": ..., "sha256": ...}`. The file must exist and match that hash, or decoding fails.
--- The policy keeps the digest as the `sha256` of its `database`, and [`Child.start`] hashes the file again just
--- before starting the core, refusing it if it changed. The core then opens the file by path, so a swap in that
--- window is not caught.
---
---     local policy = assert(PolicyJson.decode('{"grants":[{"env":"HOME"}],"setup":{"tmp":true}}'))
---     print(Sandbox.env(policy)[1], assert(policy.setup).tmp) -- HOME  true
---     local bad, why = PolicyJson.decode('{"grants":[{"path":"x","letters":"xr"}]}')
---     print(why) -- sandbox: $.grants[0].letters: "xr" is not in the order of "rwxcu", each letter once: "rx"
function PolicyJson.decode(json: string): (Sandbox.Policy) | (nil, Failure)
  local policy, why = Shape.decode_into(json, POLICY.spec)
  if policy == nil then return nil, Failure.new("sandbox: " .. tostring(why)) end
  local database = (policy.setup or {}).database
  if database ~= nil and database.sha256 == nil then
    return nil, Failure.new("sandbox: " .. FieldPath.field(DATABASE, "sha256") .. ": missing")
  end
  local verdict = Sandbox.check(policy, { exact = true })
  if not verdict.ok then return nil, Failure.new(verdict.why) end
  if database ~= nil then
    local bytes, trouble = Fs.read(database.path)
    if bytes == nil then
      return nil, Failure.new("sandbox: " .. FieldPath.field(DATABASE, "path") .. ": " .. tostring(trouble))
    end
    if Hash.hex_sha256(bytes) ~= database.sha256 then
      return nil, Failure.new("sandbox: " .. FieldPath.field(DATABASE, "sha256") .. ": " .. database.path ..
          " is not the database the text names: its SHA-256 differs")
    end
  end
  return policy
end

--- Returns `value` with empty entries removed, as [`PolicyJson.encode`] writes it. False values and arrays or objects
--- that become empty after pruning return nil, so only meaningful fields are written.
local function pruned(value: Json.Value): Json.Value?
  if value == false then return nil end
  local object = Json.object_of(value)
  if object ~= nil then
    local out: mut {string: Json.Value} = {}
    for name, each in pairs(object) do
      local kept = pruned(each)
      if kept ~= nil then out[name] = kept end
    end
    return if next(out) ~= nil then out else nil end
  end
  local list = Json.array_of(value)
  if list ~= nil then
    local out: mut {Json.Value} = {}
    for _, each in ipairs(list) do
      local kept = pruned(each)
      if kept ~= nil then out[#out + 1] = kept end
    end
    return if #out > 0 then Json.array(out) else nil end
  end
  return value
end

--- Encodes a merged policy as canonical JSON: keys in byte order, lists sorted, empty fields omitted, and profile
--- grants resolved. `set_env` values are written as `set_env_digests`, which names each variable and shows when its
--- value changes without showing the value. The same policy produces the same text, and [`PolicyJson.decode`] reads
--- it back to a policy that encodes identically.
---
--- Each digest is an unsalted SHA-256 of the value. A guessable value (a short password, a flag) can be found by
--- trying guesses, so a printed policy hides the raw value rather than protecting a secret from a reader who can
--- guess it.
---
--- A `database` is written with its path and `sha256`. A path without a digest raises and names [`Sandbox.database`],
--- the only way to attach a digest, because hashing during encode would accept whatever file is present at that
--- moment. Encode also raises if the file is unreadable or does not match its digest, so it never rebases a checked
--- database.
---
--- Profile paths belong to this host, so an encoding that resolved a profile is host-specific. Raises if the policy
--- is not merged (has a profile grant, or [`Sandbox.union`] refuses it), because the text cannot show what was
--- dropped.
---
---     local text = PolicyJson.encode(assert(Sandbox.union({ setup = { tmp = true, set_env = { MODE = "fast" } } })))
---     print(text) -- {"setup":{"set_env_digests":{"MODE":"..."},"tmp":true}}
function PolicyJson.encode(p: Sandbox.Policy): string
  if #Sandbox.profiles(p) > 0 then
    error("sandbox: encode takes a merged policy: resolve profiles with Sandbox.union first", 2)
  end
  local made, why = Sandbox.union(p)
  if made == nil then error(tostring(why), 2) end
  local merged: Sandbox.Policy = made
  local setup = merged.setup or {}
  local digests: mut {string:string} = {}
  for name, digest in pairs(setup.set_env_digests or {}) do
    digests[name] = digest
  end
  for name, value in pairs(setup.set_env or {}) do
    digests[name] = Hash.hex_sha256(value)
  end
  local database = setup.database
  if database ~= nil then
    local digest = database.sha256
    if digest == nil then
      error("sandbox: encode: database " .. database.path .. " names no digest: give it one " ..
          "with Sandbox.database(path), which hashes the file now", 2)
    end
    local bytes, trouble = Fs.read(database.path)
    if bytes == nil then error("sandbox: encode: database " .. tostring(trouble), 2) end
    if digest ~= Hash.hex_sha256(bytes) then
      error("sandbox: encode: database " .. database.path .. " is not the one the policy " ..
          "names: its SHA-256 has changed since", 2)
    end
  end
  -- The record as it is, but for `set_env`, whose values the text holds
  -- as digests.
  local whole = assert(Json.to_object(merged))
  local fields: mut {string: Json.Value} = {}
  for name, value in pairs(whole) do
    fields[name] = value
  end
  local set_up = Json.object_of(whole["setup"])
  if set_up ~= nil then
    local given: mut {string: Json.Value} = { set_env_digests = digests }
    for name, value in pairs(set_up) do
      local how = SETUP_WRITTEN[name]
      if how == nil then
        error("sandbox: encode: setup's " .. name .. " has no way to be written (PolicyJson.setup_written): say " ..
            "whether its value is written as it is or as a digest, since it may hold a secret", 2)
      end
      if how ~= "digest" then given[name] = value end
    end
    fields["setup"] = given
  end
  local kept = pruned(fields)
  if kept == nil then return "{}" end
  return (assert(Json.encode(kept)))
end

return PolicyJson
