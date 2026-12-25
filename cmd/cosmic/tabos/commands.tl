--- The commands of the tab's terminal that are the tab's own work: `cosmic tailscale` and `cosmic key`. It reads their
--- words and says theirs. What only the page can do, a passkey and a join, it asks of the page.

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Ways = require("cmd.cosmic.tabos.ways")

--- What the tab's program has for a command.
local record Desk
  --- A value of the store, "" for none.
  read: function(name: string): string
  write: function(name: string, value: string): (true) | (nil, Failure)
  --- How the tailnet stands, as the page is told it.
  status: function(): ({string: Json.Value}) | (nil, Failure)
  --- The milliseconds that a machine takes to answer.
  ping: function(host: string): (number) | (nil, Failure)
  serve: function(on: boolean): (true) | (nil, Failure)
  --- Whether a WireGuard tunnel carries every site.
  tunneled: function(): boolean
  --- The page where a person signs in to OpenRouter for a key, and gets a code.
  sign_in: function(): (string) | (nil, Failure)
  --- The key that such a code, or a key, stands for.
  signed_in: function(pasted: string): (string) | (nil, Failure)
end

--- What the page gives.
local record Asked
  --- The words after `cosmic`.
  words: {string}
  --- Whether the page did what the first answer asked of it.
  again: boolean
  --- What was typed at the question then.
  typed: string
  --- Whether a passkey seals the store.
  locked: boolean
end

--- What the page does then.
local record Answer
  --- What it shows at the end.
  text: string
  --- Whether a secret is to be kept, so that a passkey is offered first.
  seal?: boolean
  --- What it says before the question, and the address that it links there.
  before?: string
  link?: string
  --- What it asks for, hidden.
  question?: string
  --- How what it asks for begins.
  begins?: string
  --- What it joins with: the `name`, `control`, `key`, `auth` and `exit` that were given. After any of these it asks `again`.
  join?: {string: string}
  --- What of the page's own ends with the tailnet: `down` or `logout`.
  ends?: string
end

local record Commands
  type Desk = Desk
  type Asked = Asked
  type Answer = Answer
end

--- What `words` say after the first `from`: a value for each option of `takes`, and the other words. An option with false
--- takes no value.
local function options(words: {string}, from: integer, takes: {string: boolean}): ({string: string}, {string}) | (nil, Failure)
  local got: mut {string: string} = {}
  local rest: mut {string} = {}
  local at = from + 1
  while at <= #words do
    local word = words[at]!
    local name, value = word:match("^%-%-([%w-]+)=(.*)$")
    name = name or word:match("^%-%-([%w-]+)$")
    if name == nil then
      rest[#rest + 1] = word
    elseif takes[name] == nil then
      return nil, Failure.new("no such option: --" .. name)
    elseif takes[name] == false then
      got[name] = "yes"
    else
      if value == nil then
        at = at + 1
        value = words[at]
      end
      if value == nil then return nil, Failure.new("--" .. name .. " takes a value") end
      got[name] = value
    end
    at = at + 1
  end
  return got, rest
end

--- `text` with spaces up to `width` characters.
local function wide(text: string, width: integer): string
  return text .. (" "):rep(width - (utf8.len(text) or #text))
end

local function row(address: string, name: string, user: string, os: string, state: string): string
  return wide(address, 16) .. " " .. wide(name, 24) .. " " .. wide(user, 24) .. " " .. wide(os, 8) .. " " .. state .. "\n"
end

--- The string `name` of `one`, "" for none.
local function of(one: {string: Json.Value}, name: string): string
  return Json.string_of(one[name]) or ""
end

--- The machines of `status`.
local function machines(status: {string: Json.Value}): {{string: Json.Value}}
  local out: mut {{string: Json.Value}} = {}
  for _, peer in ipairs(Json.array_of(status["peers"]) or {}) do
    out[#out + 1] = Json.object_of(peer) or {}
  end
  return out
end

--- The first part of a machine's name in the tailnet, or what it calls itself.
local function short(peer: {string: Json.Value}): string
  return of(peer, "dns"):match("^[^.]+") or of(peer, "name")
end

--- A name with no final dot.
local function bare(name: string): string
  return (name:gsub("%.$", ""))
end

--- What a machine is called in a line that a shell reads: the control server wrote its name, which may be no name at all.
function Commands.word(dns: string, address: string): string
  local name = bare(dns)
  if name ~= "" and name:find("^[%w.-]+$") ~= nil and not String.starts_with(name, "-") and name:find("..", 1, true) == nil then
    return name
  end
  return (address:gsub("[^%x.:]", ""))
end

local function up(desk: Desk, asked: Asked): (Answer) | (nil, Failure)
  local got, rest = options(asked.words, 2, { ["hostname"] = true, ["login-server"] = true, ["auth-key"] = true, ["control-key"] = true, ["exit-node"] = true })
  if got == nil then return nil, rest end
  if #rest > 0 then
    return nil, Failure.new("up takes options alone: --hostname, --login-server, --auth-key, --exit-node")
  end
  local exit = got["exit-node"]
  if not asked.again then
    local join: mut {string: string} = {}
    for option, name in pairs({ ["hostname"] = "name", ["login-server"] = "control", ["control-key"] = "key", ["auth-key"] = "auth", ["exit-node"] = "exit" }) do
      local value = got[option]
      if value ~= nil then join[name] = value end
    end
    return { text = "", seal = desk.read("tab.control") == "", join = join }
  end
  local me, why = desk.status()
  if me == nil then return nil, why end
  local name = bare(of(me, "dns"))
  local text = "This tab is " .. (if name ~= "" then name else of(me, "name") end) .. ", " .. of(me, "address") .. ".\n"
  if (exit or "") ~= "" then
    text = text .. (if desk.tunneled() then
      "The WireGuard tunnel carries every site, so " .. of(me, "exit") .. " carries none until `cosmic wireguard down`.\n"
      else
      "Every site is now reached through " .. of(me, "exit") .. ", which sees each one you visit; an agent's programs, and `git` with a " ..
        "GitHub token, still use this browser. `cosmic tailscale up --exit-node=` ends that.\n"
      end)
  end
  return { text = text }
end

local function status(desk: Desk): (Answer) | (nil, Failure)
  local me, why = desk.status()
  if me == nil then return nil, why end
  local out: mut {string} = { row(of(me, "address"), of(me, "name"), "", "this tab", if me["serving"] == true then "serves its files" else "" end) }
  for _, peer in ipairs(machines(me)) do
    local exit = of(peer, "exit")
    out[#out + 1] = row(of(peer, "address"), short(peer), of(peer, "user"), of(peer, "os"),
      (if peer["online"] == true then "online" else "offline" end) ..
        (if exit == "used" then ", the exit node" elseif exit == "offered" then ", offers an exit node" else "" end))
  end
  if of(me, "exit_why") ~= "" then
    out[#out + 1] = "The exit node " .. of(me, "exit") .. " carries nothing: " .. of(me, "exit_why") .. "\n"
  end
  return { text = table.concat(out) }
end

local function tailscale(desk: Desk, asked: Asked): (Answer) | (nil, Failure)
  local verb, word = asked.words[2], asked.words[3]
  if verb == "up" then return up(desk, asked) end
  if verb == "down" then
    return { ends = "down", text = "The tab is off the tailnet. `cosmic tailscale up` brings the same machine back.\n" }
  elseif verb == "logout" then
    return { ends = "logout", text = "The machine's key is erased here. Remove the machine from the tailnet's own list too.\n" }
  elseif verb == "status" then
    return status(desk)
  elseif verb == "ping" then
    if word == nil or #asked.words > 3 then return nil, Failure.new("ping NAME") end
    local ms, why = desk.ping(word)
    if ms == nil then return nil, why end
    return { text = ("%s answered in %.1f ms\n"):format(word, ms) }
  elseif verb == "serve" then
    if not (word == "on" or word == "off") or #asked.words > 3 then
      return nil, Failure.new("serve on|off: whether the tailnet sees the files of this tab")
    end
    local ok, why = desk.serve(word == "on")
    if ok == nil then return nil, why end
    if word == "off" then return { text = "" } end
    local me, lost = desk.status()
    if me == nil then return nil, lost end
    return { text = "Your tailnet sees the files of this tab at http://" .. bare(of(me, "dns")) .. "/\n" }
  end
  return nil, Failure.new("cosmic tailscale up, down, logout, status, ping NAME or serve on|off")
end

--- Whether `text` has the form of a key that begins as `begins` says, with no more than `most` characters after that.
local function is_key(text: string, begins: string, least: integer, most: integer): boolean
  local rest = text:sub(#begins + 1)
  return String.starts_with(text, begins) and #rest >= least and #rest <= most and rest:find("^[%w_-]+$") ~= nil
end

--- Whether `text` is a key of the company `one`. OpenAI's begin as the others' do.
local function key_of(one: Ways.Company, text: string): boolean
  for _, other in ipairs(Ways.COMPANIES) do
    if #other.begins > #one.begins and String.starts_with(text, other.begins) then return false end
  end
  return is_key(text, one.begins, 10, one.most)
end

local function key(desk: Desk, asked: Asked): (Answer) | (nil, Failure)
  local got, rest = options(asked.words, 1, { clear = false })
  if got == nil then return nil, rest end
  local id, clear = rest[1], got["clear"] ~= nil
  if id == nil and not clear then
    local out: mut {string} = {}
    for _, one in ipairs(Ways.COMPANIES) do
      out[#out + 1] = one.id .. ": " .. (if desk.read("secret." .. one.id) ~= "" then "kept in this tab" else "none" end)
    end
    out[#out + 1] = "github: " .. (if desk.read("secret.github") ~= "" then "kept in this tab" else "none" end)
    return { text = table.concat(out, "\n") .. "\n" }
  end
  local company: Ways.Company? = nil
  for _, one in ipairs(Ways.COMPANIES) do
    if one.id == id then company = one end
  end
  if id == nil or #rest > 1 or (company == nil and id ~= "github") then
    return nil, Failure.new("cosmic key anthropic|openai|openrouter|github [--clear]; the key is asked for, so that no history holds it")
  end
  if clear then
    local ok, why = desk.write("secret." .. id, "")
    if ok == nil then return nil, why end
    return { text = "Forgotten.\n" }
  end
  if not asked.again then
    if company ~= nil and company.id == "openrouter" then
      local page, why = desk.sign_in()
      if page == nil then return nil, why end
      return { text = "", seal = true, question = "Code, or a key (" .. company.begins .. "…): ", begins = company.begins, link = page,
        before = "Sign in here, and copy the code that the page gives:\n\n  " }
    end
    if company ~= nil then
      return { text = "", seal = true, question = company.name .. " key (" .. company.begins .. "…): ", begins = company.begins }
    end
    return { text = "", seal = true, question = "GitHub token (github_pat_…): ", begins = "g", link = "https://github.com/settings/personal-access-tokens/new",
      before = "Make a token for the repositories you choose, with \"Contents\" and \"Pull requests\", read and write:\n\n  " }
  end
  local kept = asked.typed
  if company ~= nil and company.id == "openrouter" then
    local traded, why = desk.signed_in(asked.typed)
    if traded == nil then return nil, why end
    kept = traded
  end
  if company ~= nil then
    if not key_of(company, kept) then
      return nil, Failure.new("that is no " .. company.name .. " key; make one at " .. company.keys)
    end
  elseif asked.typed:find("-", 1, true) ~= nil or not (is_key(asked.typed, "github_pat_", 20, 250) or (asked.typed:find("^gh[pous]_") ~= nil and is_key(asked.typed, asked.typed:sub(1, 4), 20, 250))) then
    return nil, Failure.new("that is no GitHub token")
  end
  local ok, why = desk.write("secret." .. id, kept)
  if ok == nil then return nil, why end
  return { text = "Kept in this tab" .. (if asked.locked then ", encrypted under your passkey. " else "; `cosmic lock` encrypts it. " end) ..
      (if company ~= nil then
        "Programs here never see it: the page adds it to requests for " .. company.origin:gsub("^https://", "") .. ".\n"
        else
        "Only git in your terminal uses it, scripts you run there too, and with GitHub alone. Programs and agents never see it.\n"
        end) }
end

--- Does what `asked` says.
function Commands.run(desk: Desk, asked: Asked): (Answer) | (nil, Failure)
  if asked.words[1] == "tailscale" then return tailscale(desk, asked) end
  if asked.words[1] == "key" then return key(desk, asked) end
  return nil, Failure.new("no such command of the tab")
end

--- One row of the window of machines.
local record Row
  name: string
  about: string
  --- Whether it is shown as one that is not there.
  off: boolean
  --- What its button for the exit node says, and the line it types; "" for none.
  exit: string
  line: string
  --- What its `Open` opens, "" for none.
  open: string
end

--- The rows of the window of machines, from how the tailnet stands.
function Commands.rows(me: {string: Json.Value}): {{string: Json.Value}}
  local out: mut {{string: Json.Value}} = {}
  local function add(one: Row)
    out[#out + 1] = { name = one.name, about = one.about, off = one.off, exit = one.exit, line = one.line, open = one.open }
  end
  local ends = "cosmic tailscale up --exit-node="
  local carried = false
  for _, peer in ipairs(machines(me)) do
    if of(peer, "exit") == "used" then carried = true end
  end
  for _, one in ipairs(Json.array_of(me["services"]) or {}) do
    local service = Json.object_of(one) or {}
    add({ name = of(service, "name"), about = "a site of the tailnet", off = false, exit = "", line = "", open = "https://" .. of(service, "dns") .. "/" })
  end
  if of(me, "exit") ~= "" and not carried then
    add({ name = of(me, "exit"), about = "the exit node, which carries nothing: " .. of(me, "exit_why"), off = true, exit = "Stop as exit", line = ends, open = "" })
  end
  for _, peer in ipairs(machines(me)) do
    local online, exit = peer["online"] == true, of(peer, "exit")
    local offers = exit == "offered" and online
    local name = bare(of(peer, "dns"))
    add({ name = short(peer), about = of(peer, "address") .. "  " .. of(peer, "os") .. "  " .. of(peer, "user"), off = not online,
      exit = if exit == "used" then "Stop as exit" elseif offers then "Use as exit" else "" end,
      line = if exit == "used" then ends elseif offers then ends .. Commands.word(of(peer, "dns"), of(peer, "address")) else "" end,
      open = if not online then "" elseif name ~= "" then name else of(peer, "name") end })
  end
  return out
end

return Commands
