--- The commands of the tab's terminal that are the tab's own work: `cosmic tailscale`, `cosmic key`, `cosmic status` and `cosmic update`. It reads their
--- words and says theirs. What only the page can do, a passkey and a join, it has the page do ([`cmd.cosmic.tabos.talk`]).

local Carry = require("cmd.cosmic.tabos.carry")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local type Talk = require("cmd.cosmic.tabos.talk")
local Ways = require("cmd.cosmic.tabos.ways")
local type HttpClient = require("cosmic.http")

--- What the tab's program has for a command.
local record Desk
  --- A value of the store, "" for none.
  read: function(name: string): string
  write: function(name: string, value: string): (true) | (nil, Failure)
  --- How the tailnet stands, as the page is told it.
  status: function(): ({string: Json.Value}) | (nil, Failure)
  serve: function(on: boolean): (true) | (nil, Failure)
  --- Whether a WireGuard tunnel carries every site.
  tunneled: function(): boolean
  --- Where this machine is to be approved while it joins its tailnet, "" where it only waits, and nil where it does not join.
  joining: function(): string?
  --- How the WireGuard tunnel stands, in words; nil where the tab has none.
  tunnel: function(): string?
  --- Why the stored desktop is behind this one, "" where nothing is wrong.
  trouble: function(): string
  --- The short name of this desktop ([`Carry.id`]).
  id: function(): (string) | (nil, Failure)
  --- The release or the commit that this cosmic is of, where it knows.
  build: function(): string?
  --- The page as its site has it now.
  page: function(): (HttpClient.Reply) | (nil, Failure)
  --- The page where a person signs in to OpenRouter for a key, and gets a code.
  sign_in: function(): (string) | (nil, Failure)
  --- The key that such a code, or a key, stands for.
  signed_in: function(pasted: string): (string) | (nil, Failure)
end

--- What the page gives.
local record Asked
  --- The words after `cosmic`.
  words: {string}
  --- The version of the page that runs, "" where it was not published as one.
  page: string
  talk: Talk.Conversation
end

local record Commands
  type Desk = Desk
  type Asked = Asked
end

local TAILSCALE <const> = "cosmic tailscale up [--hostname=NAME] [--login-server=URL] [--control-key=KEY] [--auth-key=KEY] [--exit-node=NAME], down, logout or serve [on|off]"
local KEY <const> = "cosmic key anthropic|openai|openrouter|github [--clear | --other]; the key is asked for, so that no history holds it. --other uses the one of another device that gave way to this one"

local STATUS <const> = [[cosmic status

Says which version of the desktop runs and whether there is a newer one, whether a passkey locks
this tab, how its tailnet, its WireGuard tunnel and its store stand, and what runs in its windows.
]]
local UPDATE <const> = [[cosmic update

Loads the newest version of the desktop, where this is not it. Your windows and files come back, and
a locked tab asks for its passkey. What runs in them ends, once you say so, and what you typed into a
site is lost.
]]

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

--- What each option of `up` is for the page.
local UP <const>: {string: string} = { ["--hostname"] = "name", ["--login-server"] = "control", ["--control-key"] = "key", ["--auth-key"] = "auth", ["--exit-node"] = "exit" }

local function up(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local spec: mut {string: boolean} = {}
  for option in pairs(UP) do
    spec[option] = true
  end
  local got, _ = Flags.parse(asked.words, 3, spec)
  -- What is wrong is not said again: it may hold a key, as `-auth-key=KEY` does.
  if got == nil or #got.words > 0 then
    return nil, Failure.new("up takes options alone, each with a value: --hostname, --login-server, --control-key, --auth-key, --exit-node")
  end
  local talk, join: Talk.Conversation, mut {string: Json.Value} = asked.talk, {}
  for option, value in pairs(got.values) do
    join[UP[option]!] = value
  end
  if desk.read("tab.control") == "" then
    talk:hush(true)
    local early, over = talk:offer("")
    if early == nil then return nil, over end
    talk:hush(false)
  end
  local joined, alone = talk:does("join", join)
  if joined == nil then return nil, alone end
  local me, why = desk.status()
  if me == nil then return nil, why end
  local name = bare(of(me, "dns"))
  local text = "This tab is " .. (if name ~= "" then name else of(me, "name") end) .. ", " .. of(me, "address") .. ".\n"
  if (got.values["--exit-node"] or "") ~= "" then
    text = text .. (if desk.tunneled() then
      "The WireGuard tunnel carries every site, so " .. of(me, "exit") .. " carries none until `cosmic wireguard down`.\n"
      else
      "Every site is now reached through " .. of(me, "exit") .. ", which sees each one you visit; an agent's programs, and `git` with a " ..
        "GitHub token, still use this browser. `cosmic tailscale up --exit-node=` ends that.\n"
      end)
  end
  return text
end

local function serve(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local word = asked.words[3]
  if word == nil then
    local me, lost = desk.status()
    if me == nil then return nil, lost end
    return if me["serving"] == true then "on: your tailnet sees the files of this tab\n" else "off\n" end
  end
  if not (word == "on" or word == "off") or #asked.words > 3 then
    return nil, Failure.new("serve [on|off]: whether the tailnet sees the files of this tab")
  end
  if word == "on" then
    local got, over = asked.talk.page("let", { text = "Let your tailnet see the files of this tab?",
      why = "Any machine that your tailnet lets reach this one can then read them all, until `cosmic tailscale serve off`." })
    if got == nil then return nil, over end
    if got["yes"] ~= true then
      return nil, Failure.new("the person did not let the tailnet see the files")
    end
  end
  local ok, why = desk.serve(word == "on")
  if ok == nil then return nil, why end
  if word == "off" then return "" end
  local me, lost = desk.status()
  if me == nil then return nil, lost end
  return "Your tailnet sees the files of this tab at http://" .. bare(of(me, "dns")) .. "/\n"
end

local function tailscale(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local verb = asked.words[2]
  if verb == "up" then return up(desk, asked) end
  if verb == "serve" then return serve(desk, asked) end
  if verb == "down" or verb == "logout" then
    local ok, why = asked.talk:does(verb)
    if ok == nil then return nil, why end
    return if verb == "down" then "The tab is off the tailnet. `cosmic tailscale up` brings the same machine back.\n"
      else "The machine's key is erased here. Remove the machine from the tailnet's own list too.\n" end
  end
  return nil, Failure.new(TAILSCALE)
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

--- Has the key of `id` that gave way to another be the one that is used, and that one be the last of those that wait.
local function others(desk: Desk, id: string): (string) | (nil, Failure)
  local name = "secret." .. id
  local held, now = desk.read(name .. Carry.OTHER), desk.read(name)
  local first = held:match("^[^\n]+")
  if first == nil then return nil, Failure.new("no other key for " .. id .. " is kept") end
  local rest = held:sub(#first + 2)
  if now ~= "" and now ~= first then rest = (if rest ~= "" then rest .. "\n" else "" end) .. now end
  -- One that is in both places is no loss where the tab ends between these.
  for _, one in ipairs({ { name .. Carry.OTHER, first .. "\n" .. rest }, { name, first }, { name .. Carry.OTHER, rest } }) do
    local ok, why = desk.write(one[1]!, one[2]!)
    if ok == nil then return nil, why end
  end
  return "The other key for " .. id .. " is used now" .. (if now ~= "" then ", and the one before it is kept: the same command brings it back" else "" end) .. ".\n"
end

--- What the person gives as the key of `company`, or as the token of GitHub where that is nil: typed, or signed in for.
local function given(desk: Desk, talk: Talk.Conversation, company?: Ways.Company): (string) | (nil, Failure)
  talk:hush(true)
  local begins = if company ~= nil then company.begins else "g" end
  local typed, over = talk:offer(begins)
  if typed == nil then return nil, over end
  if company == nil then
    if typed ~= "" then return typed end
    talk:say("Make a token for the repositories you choose, with \"Contents\" and \"Pull requests\", read and write:\n\n  ")
    talk:link("https://github.com/settings/personal-access-tokens/new")
    talk:say("\n\n")
    return talk:ask("GitHub token (github_pat_…): ", { hidden = true })
  end
  if company.id ~= "openrouter" then
    if typed ~= "" then return typed end
    return talk:ask(company.name .. " key (" .. begins .. "…): ", { hidden = true })
  end
  if typed == "" then
    local page, lost = desk.sign_in()
    if page == nil then return nil, lost end
    talk:say("Sign in here, and copy the code that the page gives:\n\n  ")
    talk:link(page)
    talk:say("\n\n")
    typed, over = talk:ask("Code, or a key (" .. begins .. "…): ", { hidden = true })
    if typed == nil then return nil, over end
  end
  return desk.signed_in(typed)
end

local function key(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local got, bad = Flags.parse(asked.words, 2, { ["--clear"] = false, ["--other"] = false })
  if got == nil then return nil, bad end
  local id, clear, other = got.words[1], got.set["--clear"] == true, got.set["--other"] == true
  if id == nil and not clear and not other then
    local out: mut {string} = {}
    local function says(name: string)
      local line = name .. ": " .. (if desk.read("secret." .. name) ~= "" then "kept in this tab" else "none" end) ..
        (if desk.read("secret." .. name .. Carry.OTHER) ~= "" then ", and one of another device: `cosmic key " .. name .. " --other` uses it" else "" end)
      out[#out + 1] = line
    end
    for _, one in ipairs(Ways.COMPANIES) do
      says(one.id)
    end
    says("github")
    return table.concat(out, "\n") .. "\n"
  end
  local company: Ways.Company? = nil
  for _, one in ipairs(Ways.COMPANIES) do
    if one.id == id then company = one end
  end
  if id == nil or #got.words > 1 or (company == nil and id ~= "github") or (clear and other) then
    return nil, Failure.new(KEY)
  end
  if clear then
    local ok, why = desk.write("secret." .. id, "")
    if ok == nil then return nil, why end
    if desk.read("secret." .. id .. Carry.OTHER) ~= "" then
      ok, why = desk.write("secret." .. id .. Carry.OTHER, "")
      if ok == nil then return nil, why end
    end
    return "Forgotten.\n"
  end
  if other then return others(desk, id) end
  local typed, unkept = given(desk, asked.talk, company)
  if typed == nil then return nil, unkept end
  if company ~= nil then
    if not key_of(company, typed) then
      return nil, Failure.new("that is no " .. company.name .. " key; make one at " .. company.keys)
    end
  elseif typed:find("-", 1, true) ~= nil or not (is_key(typed, "github_pat_", 20, 250) or (typed:find("^gh[pous]_") ~= nil and is_key(typed, typed:sub(1, 4), 20, 250))) then
    return nil, Failure.new("that is no GitHub token")
  end
  local lock, over = asked.talk:lock()
  if lock == nil then return nil, over end
  local ok, why = desk.write("secret." .. id, typed)
  if ok == nil then return nil, why end
  return "Kept in this tab" .. (if lock.locked then ", encrypted under your passkey. " else "; `cosmic lock` has your passkey open it. " end) ..
    (if company ~= nil then
      "Programs here never see it: the page adds it to requests for " .. company.origin:gsub("^https://", "") .. ".\n"
      else
      "Only git in your terminal uses it, scripts you run there too, and with GitHub alone. Programs and agents never see it.\n"
      end)
end

--- The version of the page that its site has now.
local function newest(desk: Desk): (string) | (nil, Failure)
  local got, why = desk.page()
  if got == nil then return nil, why end
  local version = if got.status == 200 then got.body:match('src="/(%x%x%x%x%x%x%x%x%x%x)/app%.js"') else nil end
  if version == nil then
    return nil, Failure.new("the site did not say which version it has (status " .. tostring(got.status) .. ")")
  end
  return version
end

--- How the tailnet stands, in words.
local function tailnet(desk: Desk): string
  local me, _ = desk.status()
  local approve = desk.joining()
  if me == nil then
    if approve == nil then
      return if desk.read("tab.control") == "" then "off: `cosmic tailscale up` joins one" else "off: `cosmic tailscale up` brings this machine back" end
    end
    return if approve ~= "" then "waits for your approval at " .. approve else "joining" end
  end
  local name, exit = bare(of(me, "dns")), of(me, "exit")
  return (if name ~= "" then name else of(me, "name") end) .. ", " .. of(me, "address") ..
    (if exit ~= "" then ", with the exit node " .. exit else "" end) ..
    (if me["serving"] == true then "; its machines see the files of this tab" else "" end) ..
    (if (approve or "") ~= "" then "; it must be approved again at " .. approve! else "" end)
end

--- A line for each thing that runs, after `before`.
local function running(runs: {Talk.Running}, before: string): string
  local out: mut {string} = {}
  for i, one in ipairs(runs) do
    out[i] = before .. one.window .. ": " .. one.runs:gsub("%s+", " ") .. "\n"
  end
  return table.concat(out)
end

--- How the stored desktop stands, in words. `cosmic store` says more.
local function stored(desk: Desk): string
  local trouble = desk.trouble()
  if desk.read("store.on") == "" then
    return if desk.read("store.key") == "" then "off: this desktop is on this device alone" else "a part of this desktop is stored: see `cosmic store`" end
  end
  if trouble ~= "" then return "on, but not up to date: " .. trouble end
  if desk.read("store.due") ~= "" then
    return "on, but your passkey does not open it yet: `cosmic store on` mends that"
  end
  local last, _ = Json.decode_object(desk.read("store.last"))
  local at = if last ~= nil then Json.integer_of(last["at"]) else nil end
  if at == nil or at <= 0 then return "on: your other devices can open this desktop" end
  return "on, last change saved " .. require("cmd.cosmic.tabos.store").long(Clock.now_ns() // 1000000 - at) .. " ago: `cosmic store` says more"
end

local function status(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local lock, over = asked.talk:lock()
  if lock == nil then return nil, over end
  local runs, over2 = asked.talk:running()
  if runs == nil then return nil, over2 end
  local build, page, news = desk.build(), asked.page, ""
  if page == "" then
    news = "a cosmic on a computer serves this page: a newer cosmic there brings a newer desktop"
  else
    local there, why = newest(desk)
    news = if there == nil then "not known: " .. why.message elseif there == page then "none: this is the newest version" else "there is a newer version: `cosmic update` loads it" end
  end
  local id, unnamed = desk.id()
  local rows: {{string}} = {
    { "desktop", if id == nil then "not known: " .. unnamed.message else id end },
    { "version", (build or "of no release") .. (if page ~= "" then ", page " .. page else "" end) },
    { "updates", news },
    { "lock", if lock.locked then "on: your passkey opens this tab" else "off: `cosmic lock` has your passkey open this tab" end },
    { "tailnet", tailnet(desk) },
    { "wireguard", desk.tunnel() or "off" },
    { "store", stored(desk) },
  }
  local out: mut {string} = {}
  for i, row in ipairs(rows) do
    out[i] = ("%-10s %s\n"):format(row[1]!, row[2]!)
  end
  return table.concat(out) .. (if #runs > 0 then "runs" .. running(runs, "           "):sub(5) else "runs       nothing\n" end)
end

--- Whether something of `now` was not in `before`.
local function more(before: {Talk.Running}, now: {Talk.Running}): boolean
  local left: mut {string: integer} = {}
  for _, one in ipairs(before) do
    local name = one.window .. "\n" .. one.runs
    left[name] = (left[name] or 0) + 1
  end
  for _, one in ipairs(now) do
    local name = one.window .. "\n" .. one.runs
    left[name] = (left[name] or 0) - 1
    if left[name]! < 0 then return true end
  end
  return false
end

local function update(desk: Desk, asked: Asked): (string) | (nil, Failure)
  if asked.page == "" then
    return nil, Failure.new("a cosmic on a computer serves this page: start a newer cosmic there, then load the page again")
  end
  local there, why = newest(desk)
  if there == nil then return nil, why end
  if there == asked.page then return "This is the newest version.\n" end
  local talk = asked.talk
  local runs, over = talk:running()
  if runs == nil then return nil, over end
  while true do
    -- Said at once, as the page keeps what the terminal shows.
    talk:say(if #runs == 0 then "There is a newer version.\n" else "There is a newer version. The update ends what runs:\n\n" .. running(runs, "  ") .. "\n" end)
    if #runs > 0 then
      local typed, stopped = talk:ask("End it, and update? Type yes: ")
      if typed == nil then return nil, stopped end
      if typed ~= "yes" then return "Nothing was changed.\n" end
    end
    -- What began since is told too.
    local now, lost = talk:running()
    if now == nil then return nil, lost end
    if not more(runs, now) then break end
    runs = now
  end
  -- The page loads anew.
  local ok, failed = talk:does("update")
  if ok == nil then return nil, failed end
  return ""
end

--- Does what `asked` says: what the terminal shows at the end.
function Commands.run(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local verb = asked.words[1]
  if verb == "tailscale" or verb == "key" then
    if Flags.asks_help(asked.words, 2, {}) then
      return "usage: " .. (if verb == "key" then KEY else TAILSCALE end) .. "\n"
    end
    if verb == "key" then return key(desk, asked) end
    return tailscale(desk, asked)
  end
  if verb == "status" or verb == "update" then
    if Flags.asks_help(asked.words, 2, {}) then
      return "usage: " .. (if verb == "status" then STATUS else UPDATE end)
    end
    if #asked.words > 1 then return nil, Failure.new("cosmic " .. verb .. " takes no words") end
    if verb == "status" then return status(desk, asked) end
    return update(desk, asked)
  end
  return nil, Failure.new("no such command of the tab")
end

--- The machines and sites of the tailnet, from how it stands. `open` is the address of its site, for a machine with no scheme, `exit` is "used" for
--- the exit node and "offered" for one that may be it, and `line` is what makes it so, or ends that; each is "" for none.
function Commands.machines(me: {string: Json.Value}): {{string: Json.Value}}
  local out: mut {{string: Json.Value}} = {}
  local ends = "cosmic tailscale up --exit-node="
  local carried = false
  for _, peer in ipairs(machines(me)) do
    if of(peer, "exit") == "used" then carried = true end
  end
  for _, one in ipairs(Json.array_of(me["services"]) or {}) do
    local service = Json.object_of(one) or {}
    out[#out + 1] = { name = of(service, "name"), about = "a site of the tailnet", online = true, exit = "", line = "", open = "https://" .. of(service, "dns") .. "/" }
  end
  if of(me, "exit") ~= "" and not carried then
    out[#out + 1] = { name = of(me, "exit"), about = "the exit node, which carries nothing: " .. of(me, "exit_why"), online = false, exit = "used", line = ends, open = "" }
  end
  for _, peer in ipairs(machines(me)) do
    local online, exit, name = peer["online"] == true, of(peer, "exit"), Commands.word(of(peer, "dns"), of(peer, "address"))
    if exit ~= "used" and not (exit == "offered" and online) then exit = "" end
    out[#out + 1] = { name = short(peer), address = of(peer, "address"), os = of(peer, "os"), user = of(peer, "user"), online = online, exit = exit,
      line = if exit == "used" then ends elseif exit == "offered" then ends .. name else "" end,
      open = if not online or name == "" then "" elseif name:find(":", 1, true) ~= nil then "[" .. name .. "]/" else name .. "/" end }
  end
  return out
end

return Commands
