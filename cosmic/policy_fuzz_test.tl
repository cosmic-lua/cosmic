--- Fuzz properties for [`cosmic.policy`]'s `decode`, which reads a
--- policy from text that may come from anywhere: it is total on any
--- bytes, returning a policy or a refusal under the module's name; a
--- policy it takes merges and encodes, and its encoding decodes and
--- encodes to the same text again. `FUZZ_SEED` and `FUZZ_ITERS` pick
--- the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")
local PolicyJson = require("cosmic.policy")

--- Values a field of a policy has to get right, valid and not.
local LETTERS <const> = { "r", "rw", "rwxcu", "x", "xr", "rr", "", "z", "RX", "cu", "wc" }
local PATHS <const> = { "a", "/", "/usr", "data dir", "..", "\0", "", "\xff", "/x\u{e9}" }
local TARGETS <const> = { "h:1", "*:*", "h:*", "h:0", "h:65536", ":1", "h", "[::1]:443", "a:b:c" }
local ADDRESSES <const> = { "127.0.0.1", "127.255.255.255", "127.0.0.01", "127.0.0.256", "10.0.0.1", "127.1" }
local NAMES <const> = { "A", "HOME", "", "A=B", "\0", "TMPDIR", "x y" }
local ISOLATES <const> = { "file", "proc", "net" }
local PROMISES <const> = { "fork", "jit", "fattr", "nest", "setid", "ptrace" }
local PROFILES <const> = { "system", "cosmic", "bogus" }
local NUMBERS <const> = { 0, 1, 2, 64, 1024, -1 }
local DIGESTS <const> = { string.rep("a", 64), string.rep("A", 64), "abc", string.rep("0", 63) }

--- A list of up to `max` draws from `pool`, or nil for none.
local function list(src: Fuzz.Source, pool: {string}, max: integer): {string}?
  if src:int(0, 2) == 0 then return nil end
  local out: mut {string} = {}
  while Fuzz.more(src, #out, max) do out[#out + 1] = Fuzz.pick(src, pool) end
  if #out == 0 then return nil end
  return out
end

--- A policy as a table of the fields it names, each a draw from the pools
--- above, mostly valid.

--- `value` stored in `map` at `key`: a field of a generated policy, which
--- is untyped data the decoder is to judge.
local function put(map: mut {string:any}, key: string, value: any)
  map[key] = value
end

local function gen_policy(src: Fuzz.Source): {string:any}
  local fields: mut {string:any} = {}
  fields.profiles = list(src, PROFILES, 3) -- checked: map_field
  fields.isolate = list(src, ISOLATES, 3) -- checked: map_field
  fields.loopback = list(src, ADDRESSES, 3) -- checked: map_field
  fields.env = list(src, NAMES, 4) -- checked: map_field
  if src:int(0, 2) == 0 then
    local grants: mut {{string:string}} = {}
    while Fuzz.more(src, #grants, 6) do
      local kind = src:int(0, 3)
      if kind == 0 then
        grants[#grants + 1] = { calls = Fuzz.pick(src, PROMISES) }
      elseif kind == 1 then
        grants[#grants + 1] = { connect = Fuzz.pick(src, TARGETS) }
      else
        grants[#grants + 1] = { path = Fuzz.pick(src, PATHS), letters = Fuzz.pick(src, LETTERS),
          from = src:int(0, 3) == 0 and Fuzz.pick(src, PATHS) or nil } -- checked: and_ternary
      end
    end
    if #grants > 0 then fields.grants = grants end -- checked: map_field
  end
  -- What the start sets up, under `setup`.
  local setup: mut {string:any} = {}
  if src:int(0, 2) == 0 then
    local set_env: mut {string:string} = {}
    while Fuzz.more(src, 0, 3) do set_env[Fuzz.pick(src, NAMES)] = Fuzz.pick(src, PATHS) end
    if next(set_env) ~= nil then put(setup, "set_env", set_env) end
  end
  if src:int(0, 3) == 0 then
    put(setup, "set_env_digests", { [Fuzz.pick(src, NAMES)] = Fuzz.pick(src, DIGESTS) })
  end
  if src:int(0, 2) == 0 then put(setup, "tmp", src:int(0, 4) ~= 0) end
  if next(setup) ~= nil then put(fields, "setup", setup) end
  if src:int(0, 2) == 0 then
    fields.limits = { open_files = Fuzz.pick(src, NUMBERS), file_bytes = Fuzz.pick(src, NUMBERS), -- checked: map_field
      tmp_bytes = if src:int(0, 1) == 0 then Fuzz.pick(src, NUMBERS) else nil end,
      cpu_seconds = src:int(0, 1) == 0 and Fuzz.pick(src, NUMBERS) or nil, -- checked: and_ternary
      processes = src:int(0, 1) == 0 and Fuzz.pick(src, NUMBERS) or nil } -- checked: and_ternary
  end
  if src:int(0, 6) == 0 then fields.extra = 1 end -- checked: map_field
  return fields
end

--- The text of such a policy, now and then with bytes mutated, or bytes alone.
local function gen_text(src: Fuzz.Source): string
  local kind = src:int(0, 5)
  if kind == 0 then return Fuzz.bytes(src, 64) end
  local encoded, _ = Json.encode_any(gen_policy(src))
  local text = encoded or "{}"
  if kind <= 2 then return Fuzz.mutate(src, text, 3) end
  return text
end

local function fuzz_decode_is_total_and_refuses_under_its_name(): Fuzz.Target
  return Fuzz.target({
    name = "sandbox decode total",
    gen = gen_text,
    requires = { "decoded", "refused" },
    shares = { decoded = 0.05, refused = 0.2 },
    check = function(input: string): boolean, string
      local policy, why = PolicyJson.decode(input)
      if policy == nil then
        if not tostring(why):find("^sandbox: ") and not tostring(why):find("^sandbox: json") then
          return false, "refused without its name: " .. tostring(why)
        end
        Fuzz.label("refused")
        return true, ""
      end
      Fuzz.label("decoded")
      return true, ""
    end,
  })
end

local function fuzz_a_decoded_policy_encodes_to_text_that_encodes_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "sandbox encode round trip",
    gen = gen_text,
    requires = { "merged", "round tripped" },
    shares = { merged = 0.02 },
    check = function(input: string): boolean, string
      local policy = PolicyJson.decode(input)
      if policy == nil then return true, "" end
      -- A policy naming "cosmic" merges here; one naming a profile this
      -- host cannot give is refused by merge, which says why.
      local merged, why = Sandbox.union(policy)
      if merged == nil then
        if not tostring(why):find("^sandbox: ") then
          return false, "merge refused without its name: " .. tostring(why)
        end
        return true, ""
      end
      Fuzz.label("merged")
      local text = PolicyJson.encode(merged)
      local back, trouble = PolicyJson.decode(text)
      if back == nil then
        return false, "its encoding " .. text .. " was refused: " .. tostring(trouble)
      end
      if PolicyJson.encode(back) ~= text then
        return false, ("encoding %s decoded and encoded as %s"):format(text, PolicyJson.encode(back))
      end
      Fuzz.label("round tripped")
      return true, ""
    end,
  })
end
