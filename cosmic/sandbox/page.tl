--- The start of a program under a policy in a web page, where the page's host (core/wasm/host.mjs, `Policy`) holds it:
--- each call by which a program opens a file or a stream, starts another or signals one is the host's, so the host refuses
--- what no grant gives. [`Child.start`] asks here what of a policy ([`cosmic.sandbox`]) that host holds, and hands it on
--- as text.
--- @tree

local Failure = require("cosmic.failure")
local Grant = require("cosmic.relay.grant")
local Json = require("cosmic.json")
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

--- Why a page cannot hold `policy`, one with no profile left in it, or "". A field it has no part in is refused, never
--- passed over: a program its caller thinks held must be held so.
function Page.unsupported(policy: Rules.Policy): string
  local setup = policy.setup or {}
  if #(policy.isolate or {}) > 0 then
    return "isolate needs namespaces, which a web page has none of"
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
    return "limits." .. name .. " is not held in a web page, which limits nothing that one program uses"
  end
  if setup.user ~= nil or setup.group ~= nil then
    return "a web page has one user, so user and group cannot be chosen"
  end
  if setup.database ~= nil then
    return "setup.database is not held in a web page: start the database itself, as argv[1]"
  end
  if setup.whole == true then
    return "setup.whole is not held in a web page: a stream handed to the program stays open to it"
  end
  for name in pairs(setup.set_env_digests or {}) do
    if (setup.set_env or {})[name] == nil then
      return "set_env_digests \"" .. name .. "\" holds a digest, not a value to set"
    end
  end
  return ""
end

--- The real path of `path`, which `what` of a policy names, walked past no link that a program held to one of `roots` may
--- have put there; or nil and why.
local function real_path(what: string, path: string, roots: {PlantedLink.Root}): (string) | (nil, Failure)
  local walked = PlantedLink.walk(path, roots)
  if walked.refused ~= "" then
    return refuse(what .. " " .. string.format("%q", path) .. ": " .. walked.refused .. "; grant the real path")
  end
  local found = walked.real
  if found == nil then
    return refuse(what .. " " .. string.format("%q", path) .. ": it is not there, and must be when the program starts")
  end
  return found
end

--- What the host is told of `policy`, which [`Page.unsupported`] found nothing in, for a program that starts in
--- `cwd`, nil for this one's own. Nil and why where a path is not there, or a link that a held program may have put there leads out.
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

--- `plan` as the text that the host reads.
function Page.text(plan: Page.Plan): (string) | (nil, Failure)
  local function list(all: {Rules.Path}): {Json.Value}
    local out: mut {Json.Value} = {}
    for _, one in ipairs(all) do
      out[#out + 1] = { path = one.path, letters = one.letters }
    end
    return Json.array(out)
  end
  return Json.encode({ paths = list(plan.paths), caps = list(plan.caps), calls = Json.array(plan.calls), connect = Json.array(plan.connect) })
end

return Page
