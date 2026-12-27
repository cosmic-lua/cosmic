--- The commands of a terminal about the tab's networks, keys and version: `cosmic tailscale up`, `down`, `logout` and `serve`, `cosmic agent key`, and
--- `status`, `update` and `store key` of `cosmic desktop`. What only the page can do, a passkey and a join, it has the page do ([`cmd.cosmic.tabos.talk`]).

local KeyWords = require("cmd.cosmic.agent_key_words")
local Carry = require("cmd.cosmic.tabos.carry")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type GithubDevice = require("cosmic.github_device")
local Json = require("cosmic.json")
local Keys = require("cosmic.agent.keys")
local String = require("cosmic.string")
local Talk = require("cmd.cosmic.tabos.talk")
local Ways = require("cmd.cosmic.tabos.ways")
local type HttpClient = require("cosmic.http")
local type verb_spec = require("cmd.cosmic.verb_spec")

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
  --- How the sign-in to GitHub asks: by the page, of the Worker that passes it on.
  github: function(): GithubDevice.Options
end

--- What the page gives.
local record Asked
  read: verb_spec.Read
  --- The version of the page that runs, "" where it was not published as one.
  page: string
  --- Whether the person typed the line, which no script and no agent did.
  by_hand: boolean
  talk: Talk.Conversation
end

local record Commands
  type Desk = Desk
  type Asked = Asked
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
local function bare_name(name: string): string
  return (name:gsub("%.$", ""))
end

--- What a machine is called in a line that a shell reads: the control server wrote its name, which may be no name at all.
function Commands.word(dns: string, address: string): string
  local name = bare_name(dns)
  if name ~= "" and name:find("^[%w.-]+$") ~= nil and not String.starts_with(name, "-") and name:find("..", 1, true) == nil then
    return name
  end
  return (address:gsub("[^%x.:]", ""))
end

--- Where the desktop keeps a key.
local PLACE <const> = "this browser"

--- What each option of `up` is for the page.
local UP <const>: {string: string} = { ["--hostname"] = "name", ["--login-server"] = "control", ["--control-key"] = "key", ["--auth-key"] = "auth", ["--exit-node"] = "exit" }

local function up(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local given = asked.read.line.values
  local talk, join: Talk.Conversation, mut {string: Json.Value} = asked.talk, {}
  for option, name in pairs(UP) do
    local value = given[option]
    if value ~= nil then join[name] = value end
  end
  local name, server = given["--hostname"], given["--login-server"]
  if name ~= nil and (#name > 42 or name:find("^[a-z0-9][a-z0-9-]*$") == nil or String.ends_with(name, "-")) then
    return Talk.refused("--hostname takes small letters, digits and -")
  end
  if server ~= nil and server:find("^https?://[^%s/]+/*$") == nil then
    return Talk.refused("--login-server takes an address such as https://headscale.example.com")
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
  if (given["--exit-node"] or "") ~= "" then
    talk:warn("tailscale", if desk.tunneled() then
      "the WireGuard tunnel carries every site, so the exit node carries none until `cosmic wireguard down`"
      else "sites go through the exit node " .. of(me, "exit") .. ", which sees each one" end)
  end
  local called = bare_name(of(me, "dns"))
  return of(me, "address") .. "  " .. (if called ~= "" then called else of(me, "name") end) .. "\n"
end

local function serve(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local word = asked.read.line.words[1]
  if word == nil then
    local me, lost = desk.status()
    if me == nil then return nil, lost end
    return if me["serving"] == true then "on\n" else "off\n" end
  end
  if word ~= "on" and word ~= "off" then return Talk.refused("serve takes on or off") end
  if word == "on" then
    local got, over = asked.talk.page("let", { text = "Let the tailnet read the files of this desktop?",
      why = "Every machine that the tailnet lets reach this one can read them, until `cosmic tailscale serve off`." })
    if got == nil then return nil, over end
    if got["yes"] ~= true then
      return Talk.declined("serve: the tailnet does not read the files")
    end
  end
  local ok, why = desk.serve(word == "on")
  if ok == nil then return nil, why end
  if word == "off" then return "off\n" end
  local me, lost = desk.status()
  if me == nil then return nil, lost end
  return "http://" .. bare_name(of(me, "dns")) .. "/\n"
end

local function tailscale(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local command = asked.read.path[1]!
  if command == "up" then return up(desk, asked) end
  if command == "serve" then return serve(desk, asked) end
  local ok, why = asked.talk:does(command)
  if ok == nil then return nil, why end
  return ""
end

--- Has the key of `id` that gave way to another be the one that is used, and that one be the last of those that wait.
local function others(desk: Desk, id: string): (string) | (nil, Failure)
  local name = "secret." .. id
  local held, now = desk.read(name .. Carry.OTHER), desk.read(name)
  local first = held:match("^[^\n]+")
  if first == nil then return Talk.declined("store: there is no other key for " .. id) end
  local rest = held:sub(#first + 2)
  if now ~= "" and now ~= first then rest = (if rest ~= "" then rest .. "\n" else "" end) .. now end
  -- One that is in both places is no loss where the tab ends between these.
  for _, one in ipairs({ { name .. Carry.OTHER, first .. "\n" .. rest }, { name, first }, { name .. Carry.OTHER, rest } }) do
    local ok, why = desk.write(one[1]!, one[2]!)
    if ok == nil then return nil, why end
  end
  return "The other key for " .. id .. " is in use.\n"
end

--- `cosmic agent key github`: signs in to GitHub by the code of cosmic's App, and keeps the sign-in.
local function github(desk: Desk, talk: Talk.Conversation): (string) | (nil, Failure)
  -- Opened when one signs in: what it brings is not to hold up a start.
  local GithubSignIn = require("cosmic.agent.github_sign_in")
  local _, over = talk:offer("")
  if over ~= nil then return nil, over end
  local got, why = GithubSignIn.ask(GithubSignIn.CLIENT, desk.github(), function(code: string, url: string)
    talk:say(KeyWords.code(code))
    talk:link(url)
    talk:say(KeyWords.WAITS .. "\n")
  end, function(): (true) | (nil, Failure)
    -- It fails once the person gave the command up.
    local there, gone = talk:lock()
    if there == nil then return nil, gone end
    return true
  end)
  if got == nil then return nil, Failure.new(KeyWords.refused(why.message)) end
  local ok, unkept = desk.write("secret." .. Keys.GITHUB, got)
  if ok == nil then return nil, unkept end
  talk:say("Signed in, kept in " .. PLACE .. ". The `git` that you type in a terminal pushes and opens pull requests as you, where the App is installed: ")
  talk:link(GithubSignIn.INSTALL)
  return "\nPrograms and agents cannot use it.\n"
end

--- What the person gives as the key of `provider`: typed, or signed in for.
local function given(desk: Desk, talk: Talk.Conversation, provider: string): (string) | (nil, Failure)
  talk:hush(true)
  local begins = ""
  for _, one in ipairs(Ways.COMPANIES) do
    if one.id == provider then begins = one.begins end
  end
  local typed, over = talk:offer(begins)
  if typed == nil then return nil, over end
  if typed == "" then
    local url: string? = nil
    if provider == "openrouter" then
      local page, lost = desk.sign_in()
      if page == nil then return nil, lost end
      url = page
    end
    local question = KeyWords.question(provider, url)
    -- The address is a link in the page.
    if url ~= nil then
      local from, to = question:find(url, 1, true)
      talk:say(question:sub(1, from! - 1))
      talk:link(url)
      question = question:sub(to! + 1)
    end
    typed, over = talk:ask(question .. "\n", { hidden = true })
    if typed == nil then return nil, over end
  end
  if typed == "" then return nil, Failure.new(KeyWords.NONE_GIVEN) end
  if provider == "openrouter" then
    local key, why = desk.signed_in(typed)
    if key == nil then return nil, Failure.new(KeyWords.refused(why.message)) end
    return key
  end
  return typed
end

--- Whether a key can be kept for `name`.
local function is_provider(name: string): boolean
  return name == Keys.GITHUB or Keys.VARIABLES[name] ~= nil
end

--- `cosmic agent key`, whose keys the store of this browser holds in place of a file.
local function key(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local line = asked.read.line
  local id, clear = line.words[1], line.set["--clear"] == true
  if line.values["--app"] ~= nil then
    return Talk.refused("key: --app is not for the desktop, which signs in to GitHub by cosmic's own App")
  end
  if id == nil and not clear then
    local out: mut {string} = {}
    local function says(name: string)
      local other = desk.read("secret." .. name .. Carry.OTHER) ~= ""
      local row = KeyWords.row(name, (if desk.read("secret." .. name) ~= "" then "kept in " .. PLACE else "" end) ..
          (if other then "; another device had another: `cosmic desktop store key " .. name .. "` uses it" else "" end))
      out[#out + 1] = row
    end
    for _, name in ipairs(Keys.PROVIDERS) do
      says(name)
    end
    local signed = KeyWords.row(Keys.GITHUB, if desk.read("secret." .. Keys.GITHUB) ~= "" then "signed in, kept in " .. PLACE else "" end)
    out[#out + 1] = signed
    return table.concat(out)
  end
  if id == nil or not is_provider(id) then return Talk.refused(KeyWords.WANTS) end
  if clear then
    for _, name in ipairs({ "secret." .. id, "secret." .. id .. Carry.OTHER }) do
      if desk.read(name) ~= "" then
        local ok, why = desk.write(name, "")
        if ok == nil then return nil, why end
      end
    end
    return KeyWords.FORGOTTEN
  end
  if id == Keys.GITHUB then
    -- An agent or a script could have the person enter a code at a time, or for an account, that they did not choose.
    if not asked.by_hand then
      return Talk.declined("key: only a person signs in to GitHub: type `cosmic agent key github` in a terminal")
    end
    return github(desk, asked.talk)
  end
  local typed, unkept = given(desk, asked.talk, id)
  if typed == nil then return nil, unkept end
  local fault = Keys.fault(id, typed)
  if fault ~= nil then return nil, Failure.new(KeyWords.refused(fault)) end
  local ok, why = desk.write("secret." .. id, typed)
  if ok == nil then return nil, why end
  return KeyWords.kept(id, PLACE)
end

--- The version of the page that its site has now.
local function newest(desk: Desk): (string) | (nil, Failure)
  local got, why = desk.page()
  if got == nil then return nil, why end
  local version = if got.status == 200 then got.body:match('src="/(%x%x%x%x%x%x%x%x%x%x)/app%.js"') else nil end
  if version == nil then
    return nil, Failure.new("the site does not say which version it has (status " .. tostring(got.status) .. ")")
  end
  return version
end

--- How the tailnet stands, in words.
local function tailnet(desk: Desk): string
  local me, _ = desk.status()
  local approve = desk.joining()
  if me == nil then
    if approve == nil then return "off" end
    return if approve ~= "" then "waiting for approval at " .. approve else "joining" end
  end
  local name, exit = bare_name(of(me, "dns")), of(me, "exit")
  return (if name ~= "" then name else of(me, "name") end) .. ", " .. of(me, "address") ..
    (if exit ~= "" then ", exit node " .. exit else "" end) ..
    (if me["serving"] == true then ", serves its files" else "" end) ..
    (if (approve or "") ~= "" then "; approve it again at " .. approve! else "" end)
end

--- A line for each thing that runs, after `before`.
local function running(runs: {Talk.Running}, before: string): string
  local out: mut {string} = {}
  for i, one in ipairs(runs) do
    out[i] = before .. one.window .. ": " .. one.runs:gsub("%s+", " ") .. "\n"
  end
  return table.concat(out)
end

--- How the stored desktop stands, in words. `cosmic desktop store` says more.
local function stored(desk: Desk): string
  local trouble = desk.trouble()
  if desk.read("store.on") == "" then
    return if desk.read("store.key") == "" then "off" else "incomplete: see `cosmic desktop store`" end
  end
  if trouble ~= "" then return "on, not saved: " .. trouble end
  if desk.read("store.due") ~= "" then
    return "on, but the passkey does not open it yet: `cosmic desktop store on`"
  end
  local last, _ = Json.decode_object(desk.read("store.last"))
  local at = if last ~= nil then Json.integer_of(last["at"]) else nil end
  if at == nil or at <= 0 then return "on" end
  return "on, saved " .. require("cmd.cosmic.tabos.store").long(Clock.now_ns() // 1000000 - at) .. " ago"
end

local function status(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local lock, over = asked.talk:lock()
  if lock == nil then return nil, over end
  local runs, over2 = asked.talk:running()
  if runs == nil then return nil, over2 end
  local build, page, news = desk.build(), asked.page, ""
  if page == "" then
    news = "with the cosmic that serves this page"
  else
    local there, why = newest(desk)
    news = if there == nil then "unknown: " .. why.message elseif there == page then "none" else "a newer version: `cosmic desktop update` loads it" end
  end
  local id, unnamed = desk.id()
  local rows: {{string}} = {
    { "desktop", if id == nil then "unknown: " .. unnamed.message else id end },
    { "version", (build or "of no release") .. (if page ~= "" then ", page " .. page else "" end) },
    { "updates", news },
    { "lock", if lock.locked then "on" else "off" end },
    { "tailnet", tailnet(desk) },
    { "wireguard", desk.tunnel() or "off" },
    { "store", stored(desk) },
  }
  local out: mut {string} = {}
  for i, row in ipairs(rows) do
    out[i] = ("%-10s %s\n"):format(row[1]!, row[2]!)
  end
  return table.concat(out) .. (if #runs > 0 then "runs" .. running(runs, "           "):sub(5) else "runs       none\n" end)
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
    return nil, Failure.new("update: a cosmic serves this page; run a newer one there, then load the page again")
  end
  local there, why = newest(desk)
  if there == nil then return nil, why end
  if there == asked.page then return "This is the newest version.\n" end
  local talk = asked.talk
  local runs, over = talk:running()
  if runs == nil then return nil, over end
  while true do
    if #runs > 0 then
      talk:say(running(runs, ""))
      local sure, stopped = talk:sure("End these programs and update?", "update: nothing was changed")
      if sure == nil then return nil, stopped end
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

--- Does what `asked` says: its output.
function Commands.run(desk: Desk, asked: Asked): (string) | (nil, Failure)
  local verb, command = asked.read.argv[1], asked.read.path[1]
  if verb == "agent" then return key(desk, asked) end
  if verb == "tailscale" then return tailscale(desk, asked) end
  if command == "status" then return status(desk, asked) end
  if command == "update" then return update(desk, asked) end
  local name = asked.read.line.words[1] or ""
  if name == Keys.GITHUB or not is_provider(name) then
    return Talk.refused("key takes one of " .. table.concat(Keys.PROVIDERS, ", "))
  end
  return others(desk, name)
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
