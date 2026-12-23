--- A policy as JSON text, read and written: [`PolicyJson.decode`] reads a
--- [`Sandbox.Policy`] strictly -- a key it does not know, a value of the
--- wrong type or a letter outside "rwxcu" is refused, naming the field by
--- its path -- and [`PolicyJson.encode`] writes a merged policy
--- as canonical JSON, the same text for the same policy, with `set_env`'s
--- values as digests. It is apart from [`cosmic.sandbox`], the policy's
--- data and merge, so that a program that only runs a child under a
--- policy does not carry a JSON reader and a schema checker.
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

--- How [`PolicyJson.encode`] writes each field of a policy's `setup`
--- ([`Sandbox.Setup`]), by name: "digest" for one whose values it
--- writes as SHA-256 digests (`set_env`, whose values may be secrets,
--- and the digests of them), "checked" for one written with the digest
--- the file must still have (`database`), and "plain" for one written
--- as it is. Encode raises on a field this does not name, so a new
--- field, which may hold a secret, is written only once someone has
--- said how. The check of a "checked" field's digest is encode's own.
--- Read through [`PolicyJson.setup_written`], so no caller changes it.
local SETUP_WRITTEN <const>: {string:string} = {
  set_env = "digest", set_env_digests = "digest", database = "checked", tmp = "plain", user = "plain",
  group = "plain", whole = "plain", mark = "plain",
}

--- How [`PolicyJson.encode`] writes the setup field `name` -- "digest",
--- "checked" or "plain" -- or nil for a field it raises on.
function PolicyJson.setup_written(name: string): string?
  return SETUP_WRITTEN[name]
end

--- The setup fields [`PolicyJson.encode`] has a way to write, in byte order.
function PolicyJson.setup_fields(): {string}
  local names: mut {string} = {}
  for name in pairs(SETUP_WRITTEN) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- A policy as the text writes it, decoded strictly: the shape fails on
--- the first field in byte order. The text must give a database's digest,
--- which [`Sandbox.Policy`] may leave out: that is checked once the whole
--- shape holds, so a fault of any field is named before a missing digest.
local POLICY <const>: Shape.Typed<Sandbox.Policy> = Shape.record_of("cosmic.sandbox.Policy"):strict()

local DATABASE <const> = FieldPath.field(FieldPath.field(FieldPath.root, "setup"), "database")

--- The policy `json` holds. Strict: a key this module does not know, a
--- value of the wrong type, an `isolate` or a promise it does not name,
--- a profile it has not, and a grant whose `letters` are not in the order
--- of "rwxcu", each once, are refused. The field is named by its path
--- in both cases, a shape that is wrong (`$.limits.open_files: want integer,
--- got string`) or a content that is (`$.grants[0].letters: ...`), arrays
--- counted from 0.
--- A hand-built [`Sandbox.Policy`] is judged by [`Sandbox.union`]
--- instead, which takes any order of letters and writes them in this one.
--- A `database` is `{"path": ..., "sha256": ...}`: the file must be there
--- and hash to that, or the policy is refused. The digest is kept with the
--- policy as the `sha256` of its `database`, and [`Child.start`] hashes the
--- file again just before it starts the core on it, refusing one that has
--- changed; the core opens it by its path after that, so a file swapped in
--- that instant is not caught.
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

--- `value` with what holds nothing left out, as [`PolicyJson.encode`]
--- writes it: false, and an array or object that is empty once its own
--- members are pruned, are nil, so a field is written only where it says
--- something.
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

--- A merged policy as canonical JSON: keys in byte order, lists sorted,
--- a field with nothing in it left out, profile grants resolved away, and
--- `set_env`'s values written as `set_env_digests`, so the text names a
--- variable and shows its value changed without showing it. The same
--- policy is the same text, and [`PolicyJson.decode`] reads it back to a
--- policy that encodes to the same text again. A digest is the SHA-256 of
--- the value, unsalted: one of a value that can be guessed (a short
--- password, a flag) can be found by trying guesses, so a printed policy
--- keeps a value's change from view, not a secret from a reader who can
--- guess it. A `database` is written as its path and its `sha256`, which
--- must be there: a path alone raises, naming [`Sandbox.database`], the
--- one way a file is given a digest, since hashing at encode would bless
--- whatever is there at that moment. It also raises if the file no longer
--- hashes to the digest, so encoding never rebases a checked database, or
--- if it is unreadable. What a profile names is a path of this host, so an
--- encoding that resolved one is one host's. Raises for a policy that
--- is not merged -- one with a profile grant, or [`Sandbox.union`] would refuse
--- -- since text cannot say what was dropped.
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
