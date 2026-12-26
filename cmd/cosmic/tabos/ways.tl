--- Which way a program's connection goes from the tab, and what the browser sends with a request: the keys that the tab
--- holds are put in here, each for its own company alone. A program holds a word in place of a key.
---
--- A host and a path are given as the browser reads them, since the browser is what goes there.

local Failure = require("cosmic.failure")
local HostName = require("internal.cosmic.host_name")
local Ip = require("internal.cosmic.ip")
local Packet = require("cosmic.netstack.packet")
local String = require("cosmic.string")

--- A company whose models `cosmic agent` asks.
local record Company
  --- What the store calls its key.
  id: string
  --- What people call it.
  name: string
  --- The variable that a program finds the key in.
  env: string
  --- What a program holds in place of the key.
  stands: string
  origin: string
  --- The paths that the key goes to.
  paths: {string}
  --- Whether it goes to what lies under them too.
  under: boolean
  --- How its keys begin, and how many characters may follow.
  begins: string
  most: integer
  --- Where a person makes one.
  keys: string
  --- What a browser must send beside the key.
  headers: {string: string}
end

--- What a program asks of a site by the browser.
local record Request
  origin: string
  method: string
  path: string
  --- Its headers, a name in small letters and a value each.
  headers: {{string}}
  --- What it sends to the GraphQL API of GitHub, "" for any other.
  query?: string
  --- Whether it is `git`, started by a terminal's shell for the person.
  git: boolean
  --- Whether it is an agent, which reaches the models with no question: the keys that go there are the tab's alone then, as
  --- another's would tell its account what the agent read.
  keyed: boolean
  --- Whether a program of an agent's sends it, which spends no key of a model.
  inside: boolean
end

--- A request as the browser is to send it.
local record Sent
  headers: {{string}}
  --- Whether a key is in it: it is led nowhere else then.
  secret: boolean
end

local record Ways
  type Company = Company
  type Request = Request
  type Sent = Sent
  COMPANIES: {Company}
  --- What `git` holds in place of the token for GitHub.
  GITHUB: string
end

Ways.COMPANIES = {
  { id = "anthropic", name = "Anthropic", env = "ANTHROPIC_API_KEY", stands = "sk-ant-kept-by-this-tab",
    begins = "sk-ant-", most = 500, keys = "https://platform.claude.com/settings/keys",
    origin = "https://api.anthropic.com", paths = { "/v1/messages", "/v1/models" }, under = false,
    headers = { ["anthropic-dangerous-direct-browser-access"] = "true" } },
  { id = "openai", name = "OpenAI", env = "OPENAI_API_KEY", stands = "sk-kept-by-this-tab",
    begins = "sk-", most = 500, keys = "https://platform.openai.com/api-keys",
    origin = "https://api.openai.com", paths = { "/v1/responses", "/v1/chat/completions", "/v1/models" }, under = false, headers = {} },
  { id = "openrouter", name = "OpenRouter", env = "OPENROUTER_API_KEY", stands = "sk-or-v1-kept-by-this-tab",
    begins = "sk-or-", most = 200, keys = "https://openrouter.ai/keys",
    origin = "https://openrouter.ai", paths = { "/api/v1/chat/completions", "/api/v1/responses", "/api/v1/messages", "/api/v1/models", "/api/v1/generation" },
    under = true, headers = {} },
}
Ways.GITHUB = "github-token-kept-by-this-tab"
local GIT_HOST_API <const> = "https://api.github.com"

--- Whether the public is never asked for `host`: a name or an address of a tailnet, whose names end in `suffix` ("" for
--- none known), or of a private network. What the browser would read as an address, though it is not written as one
--- (`2130706433`), may be private. A domain itself, which others' names lie under, is the public's: `example.com` has a
--- site where a tailnet's names end in it.
function Ways.own(host: string, suffix: string): boolean
  local name = Ip.unmap_text(HostName.bare(host))
  if name == "" or HostName.is_local(name) or Ip.partial(name) then return true end
  local bytes = Packet.address(name)
  if bytes ~= nil then return Ip.tailscale(bytes) end
  for _, domain in ipairs({ "ts.net", "internal", suffix }) do
    if HostName.under(name, domain) and name ~= HostName.bare(domain) then
      return true
    end
  end
  return false
end

--- What the names of a tailnet end in, where `dns` is a machine's whole name there; "" where that is one label alone,
--- which would be a whole part of the public's names, such as com.
function Ways.suffix(dns: string): string
  local rest = dns:lower():gsub("%.$", ""):match("^[^.]*%.(.*)$") or ""
  return if String.contains(rest, ".") then rest else "" end
end

--- The name and the port ("" for none) in `typed`, which has no scheme: of `me:word@grafana:3000/d`, `grafana` and `3000`. An IPv4
--- address in IPv6's form is that of IPv4.
function Ways.host(typed: string): (string, string)
  local at = (typed:match("^[^/?#]*") or ""):gsub("^.*@", "")
  local host = (at:match("^%[([^%]]*)%]") or at:match("^[^:]*") or ""):lower():gsub("%.$", "")
  local high, low = host:match("^::ffff:(%x+):(%x+)$")
  local a, b = math.tointeger(tonumber(high or "", 16)), math.tointeger(tonumber(low or "", 16))
  if a ~= nil and b ~= nil then host = ("%d.%d.%d.%d"):format(a >> 8, a & 255, b >> 8, b & 255) end
  return host, at:match(":(%d+)$") or ""
end

--- The addresses to try, in this order, for `typed`, which has no scheme. A `public` site is asked by https, or by http at a port that it
--- names, and never by less because it was not reached. A machine's site is mostly http, and one of a Tailscale `service` is https; where nothing
--- listens for the one, the other is tried.
function Ways.sites(typed: string, service: boolean, public: boolean): {string}
  local http, https = "http://" .. typed, "https://" .. typed
  local host, port = Ways.host(typed)
  if public then return { if port ~= "" and port ~= "443" then http else https end } end
  return if service or String.ends_with(host, ".ts.net") then { https, http } else { http, https } end
end

--- Whether `host` is a company's, whose key goes by the browser alone.
function Ways.company(host: string): boolean
  for _, one in ipairs(Ways.COMPANIES) do
    if one.origin == "https://" .. host then return true end
  end
  return false
end

--- Whether a key of `one` goes to `path`.
local function takes(one: Company, path: string): boolean
  for _, open in ipairs(one.paths) do
    if path == open or (one.under and String.starts_with(path, open .. "/")) then return true end
  end
  return false
end

--- Whether `body` asks GitHub's GraphQL API for texts of one repository, as [`cosmic.github_carrier`] does, and for nothing else: that
--- API could change all that the token may.
local function asks_texts(body: string): boolean
  local inner = body:match('^{"query":"query{repository%(owner:\\"[%w-]+\\",name:\\"[%w_.-]+\\"%){(.*)}}"}$')
  if inner == nil then return false end
  return (inner .. " "):gsub('b%d+:object%(oid:\\"%x+\\"%){%.%.%.on Blob{text}} ', "") == ""
end

--- Whether the token for GitHub goes with `method` to `path`: what `git` and `git pr` ask, and nothing else of the account.
local function takes_token(method: string, path: string, query: string): boolean
  if path == "/graphql" then return method == "POST" and asks_texts(query) end
  local rest = path:match("^/repos/[%w_.-]+/[%w_.-]+(.*)$")
  if rest == nil then return false end
  if method == "GET" then
    if rest == "" then return true end
    local part = (rest .. "/"):match("^/(%l+)/")
    return part == "git" or part == "commits" or part == "pulls"
  elseif method == "POST" then
    return rest == "/pulls" or rest == "/git/blobs" or rest == "/git/trees" or rest == "/git/commits" or rest == "/git/refs"
  end
  return method == "PATCH" and rest:find("^/git/refs/heads/.") ~= nil
end

--- `asked` as the browser is to send it, with the key that `key` gives for a name of the store in place of the word that
--- stands for it. It fails where that word is sent anywhere but where the key goes.
function Ways.send(asked: Request, key: function(name: string): string): (Sent) | (nil, Failure)
  local headers: mut {{string}} = {}
  local more: mut {string: string} = {}
  local secret = false
  local path = asked.path:lower()
  local coded = String.contains(path, "%2f") or String.contains(path, "%5c")
  for _, pair in ipairs(asked.headers) do
    local name, value = pair[1] or "", pair[2] or ""
    local put = value
    for _, one in ipairs(Ways.COMPANIES) do
      local bare = name == "x-api-key" and value == one.stands
      if not bare and not (name == "authorization" and value == "Bearer " .. one.stands) then
        if asked.keyed and asked.origin == one.origin and (name == "x-api-key" or name == "authorization") then
          return nil, Failure.new("an agent goes to " .. one.name .. " with the key that this tab keeps alone: set it with `cosmic key " .. one.id .. "`")
        end
        continue
      end
      if asked.inside then
        return nil, Failure.new("what an agent starts asks no model with the key that this tab keeps: the " .. one.name .. " key is for `cosmic agent` alone")
      end
      if asked.origin ~= one.origin or coded or not takes(one, asked.path) then
        return nil, Failure.new("the " .. one.name .. " key goes to the models of " .. one.origin:gsub("^https://", "") .. " alone")
      end
      put = if bare then key(one.id) else "Bearer " .. key(one.id) end
      secret = true
      for beside, said in pairs(one.headers) do
        more[beside] = said
      end
    end
    if name == "authorization" and value == "Bearer " .. Ways.GITHUB then
      if not asked.git or asked.origin ~= GIT_HOST_API or coded or String.contains(path, "%2e") or not takes_token(asked.method, asked.path, asked.query or "") then
        return nil, Failure.new("the GitHub token goes to the repositories of api.github.com alone, for `git`")
      end
      put = "Bearer " .. key("github")
      secret = true
    end
    -- GitHub takes the version of its API that it answers with anyway, and not every browser may name it.
    if asked.origin == GIT_HOST_API and name == "x-github-api-version" then continue end
    headers[#headers + 1] = { name, put }
  end
  -- Once each, whatever the program sent.
  local out: mut {{string}} = {}
  for _, pair in ipairs(headers) do
    if more[pair[1] or ""] == nil then out[#out + 1] = pair end
  end
  for name, value in pairs(more) do
    out[#out + 1] = { name, value }
  end
  return { headers = out, secret = secret }
end

return Ways
