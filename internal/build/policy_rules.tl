--- Rules for a test module's `policy` declaration ([`cosmic.test`]'s `Policy`) as the build reads it without running
--- the module: the data a declaration holds and the [`Declared`] value it produces. [`cosmic.test`] cannot be
--- required here because the writer's identity would then include it. Instead, both modules require the leaf
--- [`internal.cosmic.test_policy`] to translate a policy into a declaration, and this module adds the path and
--- loopback rules, the known caches, and the host requirements. A module whose `policy` call passes anything outside
--- what this module reads fails to load; cosmic/test_policy_test.tl tests both readers against the same cases.
---
--- [`internal.build.syntax_analyzer`] reads the call from a syntax tree into a [`policy_rules.PolicyData`] and
--- applies the rules here.

local type Lexer = require("lang.lexer")
local cache_names = require("internal.build.cache_names")
local host_names = require("internal.build.host_names")
-- A leaf that requires nothing, so it adds no module to what this module reaches.
local Ip = require("cosmic.net.ip")
-- A leaf too: the terms of a policy, which cosmic.test shares.
local TestPolicy = require("internal.cosmic.test_policy")

local record policy_rules
  --- A test module's `policy` declaration ([`cosmic.test`]), read as data and representing [`Test.Needs`] (see
  --- `inputs_of` in the analyzers). A flag not set by the declaration reads as undeclared.
  record Declared
    --- The place of the declaring call, or nil if not declared in source.
    mut place?: Lexer.Place
    reads: mut {string}
    --- The paths in `reads` that tests may run ([`Test.policy`] grants of "rx" on tree paths), or nil or empty if
    --- none.
    mut runs?: mut {string}
    host: mut {string}
    mut env: mut {string}
    mut network: mut {string}
    mut tool: boolean
    mut lua: boolean
    mut nests: boolean
    --- Whether its tests give a file the setuid or setgid bit ([`cosmic.test`]'s `setid`).
    mut setid?: boolean
    mut noexec: boolean
    mut store: boolean
    mut system: boolean
    --- Whether a key holds the processor's features ([`Test.policy`]'s
    --- `cpu_features`).
    mut cpu_features?: boolean
    --- Whether its tests read the text-derived rows of their closure's store
    --- ([`Test.policy`]'s `store_text`).
    mut store_text?: boolean
    caches: mut {string}
    --- Files in the project root's parent directory granted by the policy (`/parent/<file>`), relative to that parent
    --- directory.
    mut parent?: mut {string}
    --- The host requirements a policy declares ([`Test.policy`]'s
    --- `requires`), as written.
    mut requires: mut {string}
    --- Per-test timeout in seconds granted by the policy as a longer limit than the run's own ([`Test.policy`]'s
    --- `timeout`), or nil if none.
    mut timeout?: integer
  end

  --- What a `policy` declaration holds, as the build reads it from the
  --- source: [`test_policy.Policy`].
  type PolicyData = TestPolicy.Policy
  --- A grant of a [`PolicyData`]: [`test_policy.Grant`].
  type Grant = TestPolicy.Grant
  --- The limits of a [`PolicyData`]: [`test_policy.Limits`].
  type Limits = TestPolicy.Limits

  --- Returns an error message if `value` is not a valid entry for the declaration list `field` (`reads` for tree
  --- grants, `host` for host grants, `env`, or `network` for loopback addresses), or "" if it is valid. Checks the
  --- path rules and the loopback rule. The message names the field as written in the policy.
  entry_trouble: function(field: string, value: string): string

  --- Returns the declaration for policy `data` (with the same refusals as [`Test.needs_of`] of cosmic.test), or nil
  --- and an error message if `data` is invalid. `place` is the location of the call that declares the policy.
  declared: function(data: PolicyData, place?: Lexer.Place): Declared?, string
end

--- The rule for a policy's `loopback` field, as stated in a refusal message.
local LOOPBACK_ONLY <const> = "loopback takes loopback addresses 127.a.b.c only: no test " ..
  "reaches another host, whose answer no key holds (::1 and localhost included), so one " ..
  "that needs a service starts its own on 127.0.0.1"

--- Returns an error message if `host` cannot be declared in `loopback`, or "" if it is valid. Only spellings accepted
--- by [`cosmic.net.ip`]'s `loopback4` are valid. Names that a lookup might resolve elsewhere, `localhost`, `::1`,
--- `*`, and `127.0.0.1:8080` (whose port a request's host leaves out) are refused.
local function loopback_trouble(host: string): string
  if Ip.loopback4(host) then return "" end
  return string.format("loopback %q: %s", host, LOOPBACK_ONLY)
end

--- The refusal message when a host grant names a directory.
local HOST_FILES <const> = "a grant of the host names files, or /proc: grant the files the tests read"

--- Returns an error message if grant `path` is invalid, or "" if it is valid. `path` is a tree path relative to the
--- tree root when `absolute` is false, or a host path when `absolute` is true. Neither may contain "..", ".", an
--- empty segment (which a prefix match would read as another path), or a segment starting with "$" (no grant takes a
--- variable). A host grant must name a file or /proc (R3): a path with a trailing "/" is refused here, and a path
--- that is a directory on the host fails its tests when they start ([`internal.build.test_inputs`]' `resolve`).
local function path_trouble(path: string, absolute: boolean): string
  if path == "" then return "an empty path" end
  local quoted = "\"" .. path .. "\""
  if absolute and path:sub(-1) == "/" and path:sub(1, 6) ~= "/proc/" then
    return quoted .. " names a directory; " .. HOST_FILES
  end
  local inner = path:gsub("^/", ""):gsub("/$", "")
  for name in (inner .. "/"):gmatch("([^/]*)/") do
    if name == "" or name == "." or name == ".." then
      return quoted .. " names \"" .. name .. "\"; spell the path plainly"
    end
    if name:sub(1, 1) == "$" then
      return quoted .. " names a variable; no grant takes one, so write the path out"
    end
  end
  return ""
end

--- Returns an error message if `value` is invalid for declaration list `field` (`reads` for tree grants, `host` for
--- host grants, `env`, or `network` for loopback addresses), or "" if it is valid. Applies the path and loopback
--- rules, and names the policy field in the message.
function policy_rules.entry_trouble(field: string, value: string): string
  if field == "network" then
    -- [`loopback_trouble`] already names the field and the host.
    return loopback_trouble(value)
  end
  local trouble = ""
  if field == "env" then
    if value == "" then trouble = "an empty name" end
  else
    trouble = path_trouble(value, field == "host")
  end
  if trouble ~= "" then
    return (if field == "env" then "env" else "grants" end) .. ": " .. trouble
  end
  return ""
end

--- Returns an error message if `name` is not a host cache known to [`internal.build.cache_names`], or "" if it is.
local function cache_fault(name: string): string
  if cache_names.names[name] ~= nil then return "" end
  local known: mut {string} = {}
  for each in pairs(cache_names.names) do
    known[#known + 1] = each
  end
  table.sort(known)
  return "no cache " .. name .. "; the caches are " .. table.concat(known, ", ")
end

--- Returns the declaration for policy `data` using [`test_policy.declared`] (also used by [`Test.needs_of`]) with the
--- build's known caches and host requirements. Returns nil and an error message if `data` is invalid.
function policy_rules.declared(data: policy_rules.PolicyData, place?: Lexer.Place): policy_rules.Declared?, string
  local found, trouble = TestPolicy.declared(data, cache_fault)
  if found == nil then return nil, trouble end
  local fine, why = host_names.check(found.requires, { system = found.system, host = found.host, env = found.env })
  if not fine then return nil, why end
  return {
    place = place, reads = found.reads, runs = found.runs, host = found.host, env = found.env, network = found.network,
    tool = found.tool, lua = found.lua, nests = found.nests, setid = found.setid, noexec = found.noexec, store = found.store,
    system = found.system, cpu_features = found.cpu_features, store_text = found.store_text,
    caches = found.caches, parent = found.parent, requires = found.requires, timeout = found.timeout,
  }, ""
end

return policy_rules
