--- Policy support for starting a program in a web page, where the page's host (core/wasm/host.mjs, `Policy`) enforces
--- the policy. Every call to open a file or stream, start a program, or signal one goes through the host, which
--- refuses anything no grant allows. [`Child.start`] checks here what part of a [`cosmic.sandbox`] policy the host
--- supports and passes it on as text.
--- @tree

local Failure = require("cosmic.failure")
local Grant = require("cosmic.relay.grant")
local PlantedLink = require("internal.cosmic.planted_link")
local type Rules = require("cosmic.sandbox")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")

local record Page
  --- What the host is told, each path real.
  record Plan
    paths: mut {Rules.Path}
    caps: {Rules.Path}
    calls: {Rules.Promise}
    connect: {string}
  end
end

local refuse <const> = Failure.refuser("sandbox")

--- Returns why a web page cannot hold `policy` (with no profiles left in it), or "" if it can. Any field the page
--- does not support is refused, never ignored, so a program is always held to what its caller asked for.
function Page.unsupported(policy: Rules.Policy): string
  local setup = policy.setup or {}
  if #(policy.isolate or {}) > 0 then
    return "isolate needs namespaces, which a web page does not have"
  end
  if #rules.loopback(policy) > 0 then
    return "loopback needs a network of the program's own, and the programs of a web page share one"
  end
  if #rules.credentials(policy) > 0 then
    return "credential needs the network relay, which cannot run in a web page"
  end
  for _, promise in ipairs(rules.calls(policy)) do
    if promise ~= "fork" and promise ~= "fattr" then
      return "calls \"" .. promise .. "\" does not exist in a web page"
    end
  end
  for _, grant in ipairs(rules.paths(policy)) do
    if grant.from ~= nil then
      return "grant from needs isolate \"file\", which a web page does not have"
    end
    if grant.letters:find("u", 1, true) ~= nil then
      return "grant \"" .. grant.path .. "\" gives u, and a web page has no unix sockets"
    end
  end
  for _, target in ipairs(rules.connects(policy)) do
    if Grant.parse(target) == nil then
      return "connect \"" .. target .. "\" names nodes of a tailnet, which a web page cannot look up: name a host"
    end
  end
  local limits = policy.limits or {}
  -- A field that is nil makes no entry.
  local given = { open_files = limits.open_files, file_bytes = limits.file_bytes, cpu_seconds = limits.cpu_seconds,
    processes = limits.processes, tmp_bytes = limits.tmp_bytes, memory_bytes = limits.memory_bytes, cpu_percent = limits.cpu_percent }
  for name in pairs(given) do
    return "limits." .. name .. " is not enforced in a web page, which does not limit what a program uses"
  end
  if setup.user ~= nil or setup.group ~= nil then
    return "a web page has one user, so user and group cannot be chosen"
  end
  if setup.database ~= nil then
    return "setup.database is not supported in a web page: start the database itself as argv[1]"
  end
  if setup.whole == true then
    return "setup.whole is not supported in a web page: a stream handed to the program stays open to it"
  end
  for name in pairs(setup.set_env_digests or {}) do
    if (setup.set_env or {})[name] == nil then
      return "set_env_digests \"" .. name .. "\" holds a digest, not a value to set"
    end
  end
  return ""
end

--- Returns the real path of `path` (named by `what` in a policy), refusing any link that a program held to one of
--- `roots` could have planted. Returns nil and a Failure on error.
local function real_path(what: string, path: string, roots: {PlantedLink.Root}): (string) | (nil, Failure)
  local walked = PlantedLink.walk(path, roots)
  if walked.refused ~= "" then
    return refuse(what .. " " .. string.format("%q", path) .. ": " .. walked.refused .. "; grant the real path")
  end
  local found = walked.real
  if found == nil then
    return refuse(what .. " " .. string.format("%q", path) .. ": does not exist, and must exist when the program starts")
  end
  return found
end

--- Returns the plan to send to the host for `policy` (which must pass [`Page.unsupported`]) for a program starting in
--- `cwd` (or this process's current directory if `cwd` is nil). Returns nil and a Failure if a path does not exist or
--- a link that a held program could have planted leads out.
function Page.plan(policy: Rules.Policy, cwd?: string): (Page.Plan) | (nil, Failure)
  local here, trouble, errno = sys.realpath(cwd or ".")
  if here == nil then return nil, Failure.within(Failure.of_errno(errno, trouble), cwd or ".") end
  local named = rules.named(policy, here)
  local roots: mut {PlantedLink.Root} = {}
  for _, grant in ipairs(rules.paths(named)) do
    local real, _ = sys.realpath(grant.path)
    if real ~= nil then
      roots[#roots + 1] = { real = real, writes = grant.letters:find("[wc]") ~= nil }
    end
  end
  local paths: mut {Rules.Path} = {}
  for _, grant in ipairs(rules.paths(named)) do
    local path, why = real_path("grant", grant.path, roots)
    if path == nil then return nil, why end
    paths[#paths + 1] = { path = path, letters = grant.letters }
  end
  local caps: mut {Rules.Path} = {}
  for _, cap in ipairs(rules.caps(named)) do
    local path, why = real_path("cap", cap.at_most, roots)
    if path == nil then return nil, why end
    caps[#caps + 1] = { path = path, letters = cap.letters }
  end
  return { paths = paths, caps = caps, calls = rules.calls(named), connect = rules.connects(named) }
end

--- Returns `plan` encoded as the JSON the host reads. It is written here rather than with [`cosmic.json`] so edits to
--- that module do not affect everything that starts a child. Refuses non-UTF-8 text because the host would read a
--- different path.
function Page.text(plan: Page.Plan): (string) | (nil, Failure)
  local function quoted(text: string): string
    return '"' .. (text:gsub('[%c"\\]', function(c: string): string
      return ("\\u%04x"):format(c:byte()!)
    end)) .. '"'
  end
  local function paths(all: {Rules.Path}): string
    local out: mut {string} = {}
    for _, one in ipairs(all) do
      out[#out + 1] = '{"letters":' .. quoted(one.letters) .. ',"path":' .. quoted(one.path) .. "}"
    end
    return "[" .. table.concat(out, ",") .. "]"
  end
  local function words(all: {string}): string
    local out: mut {string} = {}
    for _, one in ipairs(all) do
      out[#out + 1] = quoted(one)
    end
    return "[" .. table.concat(out, ",") .. "]"
  end
  local text = '{"calls":' .. words(plan.calls) .. ',"caps":' .. paths(plan.caps) .. ',"connect":' .. words(plan.connect) ..
    ',"paths":' .. paths(plan.paths) .. "}"
  if utf8.len(text) == nil then
    return refuse("a path or host in the policy is not valid UTF-8, which a web page requires")
  end
  return text
end

return Page
