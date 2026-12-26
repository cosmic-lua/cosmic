--- A small operating system in a browser tab: a Tailscale node of its own, files and keys in
--- SQLite, connections for the programs of its terminal, and a site on the tailnet. The page draws the windows and asks for the rest
--- over one stream, a JSON object a line: `{id, do, ...}` one way, `{id, ok, ...}` or
--- `{event, ...}` the other. `cosmic desktop --node` runs it ([`cmd/cosmic/main.tl`]).
--- @tree

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Home = require("cmd.cosmic.tabos.home")
local Layout = require("cmd.cosmic.tabos.layout")
local HttpClient = require("cosmic.http")
local Json = require("cosmic.json")
local type Oauth = require("cosmic.oauth")
local type McpServer = require("cosmic.mcp.server")
local type Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Router = require("cosmic.net.router")
local Sites = require("cmd.cosmic.tabos.sites")
local Highlight = require("cosmic.highlight")
local Html = require("cosmic.html")
local Markdown = require("cosmic.markdown")
local type Measure = require("cmd.cosmic.tabos.measure")
local Stream = require("cosmic.stream")
local type Commands = require("cmd.cosmic.tabos.commands")
local type Stored = require("cmd.cosmic.tabos.store")
local Story = require("cmd.cosmic.tabos.story")
local type Key = require("cosmic.key")
local Tls = require("cosmic.tls")
local Tunnels = require("cmd.cosmic.tabos.tunnel")
local TailKey = require("cosmic.tailnet.key")
local Tailnet = require("cosmic.tailnet")
local Url = require("cosmic.url")
local Ways = require("cmd.cosmic.tabos.ways")
local Open = require("cosmic.open")
local Settings = require("cosmic.settings")
local Shape = require("cosmic.shape")

local type Ask = {string: Json.Value}

--- The directory of the store, "" where nothing says.
local DATA <const> = Env.get("TAB_DATA") or ""
local WAIT <const> = Clock.seconds(20)
local MOST <const> = 24 * 1024 * 1024
--- What new windows begin with, and the model of `cosmic agent`: the lines of [`cosmic.settings`].
local DEFAULTS <const> = ".config/cosmic/settings"
--- How long after one look for something to store comes the next.
local SAVE_EVERY <const> = Clock.seconds(60)
--- How many of its own works the program notes until the page asks it to keep them.
local TOOK_MOST <const> = 5000

--- `text` with "?" for each byte past ASCII, where it is not UTF-8.
local function plain(text: string): string
  if utf8.len(text) ~= nil then return text end
  return (text:gsub("[\x80-\xff]", "?"))
end

--- Whether `path` is of the programs' own home, which the tab's site never offers.
local function hidden(path: string): boolean
  return path:find("^%.") ~= nil or path:find("/.", 1, true) ~= nil
end

--- A string the store holds, "" for none.
local function words(held: (string | false)?): string
  return if held is string then held else "" end
end

--- What a window asks a site for, as `ask` says it.
local function asked(ask: Ask): (Sites.Ask) | (nil, Failure)
  local url, method, body, from, at = ask["url"], ask["method"], ask["body"], ask["from"], ask["at"]
  if not (url is string) then return nil, Failure.new("fetch takes a url") end
  local headers: mut {string: string} = {}
  for name, value in pairs(Json.object_of(ask["headers"]) or {}) do
    if value is string then headers[name] = value end
  end
  return { url = url, method = if method is string then method:upper() else "GET" end, headers = headers,
    body = if body is string then Codec.unbase64(body) else nil end, from = if from is string then from else "" end, page = ask["page"] == true, at = if at is string then at else nil end, lost = false }
end

--- A question of the desktop's server that the page has not answered yet, or its answer.
local record Asked
  mut value?: Ask
  mut why?: string
end

--- What the program is made of while it runs.
local class Desk
  page: Stream.Writer
  keys: Home.Keys
  files: Home.Files
  mut story: Story.Story
  mut sites: Sites.Sites
  --- The answers that are read as they come, by number.
  streams: mut {integer: HttpClient.Response}
  --- Held while a line goes to the page.
  turn: Poll.Lock
  --- The WireGuard tunnel, where the tab has one.
  tunnel: Tunnels.Tunnel
  mut node?: Tailnet.Node
  mut up: boolean
  --- Where a person approves this machine, while that is waited for, or "".
  mut login: string
  mut site?: Net.Acceptor
  --- The connections the terminal's programs dialed, by number.
  conns: mut {integer: Net.Conn}
  --- What waits for a call from the tailnet for a program, by the number that its connection will have.
  listeners: mut {integer: Net.Acceptor}
  mut dialed: integer
  --- The desktop's server of each agent that runs, by the page's number for it.
  agents: mut {integer: McpServer.Instance}
  --- The questions the page holds, by number.
  asked: mut {integer: Asked}
  mut questions: integer
  --- What the page's challenge of a sign-in to OpenRouter was made from, until one signed in.
  mut pkce?: Oauth.Pkce
  answers: Poll.Waiters
  --- The stored desktop, once something asks for it; why its last save did not work, "" where it did; and whether another device saved apart.
  mut stored?: Stored.Store
  mut unsaved: string
  mut split: boolean
  --- Whether the store could not be asked for that, or not be followed: the next save asks again, also where nothing changed here.
  mut unsure: boolean
  --- What the tab measured, once something is kept of it, and what this did since the last time.
  mut measured?: Measure.Measures
  mut took: mut {Measure.Took}
  --- What the person's open.tl gave.
  mut rules: {Open.Rule}
  mut sizes: {Open.Size}

  --- A string that the store holds by `name`, "" for none.
  function kept(self, name: string): string
    return words((self.keys:read(name)))
  end

  function send(self, value: Ask)
    local text = Json.encode(value)
    if text == nil then
      -- A site's or a machine's own bytes, which need not be UTF-8: never a reason to stop.
      local clean: mut {string: Json.Value} = {}
      for name, v in pairs(value) do
        clean[name] = if v is string then plain(v) else v end
      end
      text = Json.encode(clean)
    end
    if text == nil then
      local id = value["id"]
      if id == nil then return end
      text = assert(Json.encode({ id = if id is number then id else 0 end, error = "the answer has bytes that are not text" }))
    end
    if self.turn:acquire() then
      local _, _ = self.page:write(text .. "\n")
      self.turn:release()
    end
  end

  function event(self, name: string, more: mut {string: Json.Value})
    more["event"] = name
    self:send(more)
  end

  --- The node, once it is up.
  function online(self): (Tailnet.Node) | (nil, Failure)
    local node = self.node
    if node == nil or not self.up then
      local out = self:way_out()
      if out == "" then return nil, Failure.new("this tab is not on a tailnet yet") end
      return nil, Failure.new("this tab is not on its tailnet yet, whose exit node " .. out ..
          " carries every site: `cosmic tailscale up --exit-node=` ends that")
    end
    return node
  end

  --- What carries a connection now: the tailnet, the tunnel, or both.
  function ways(self): (Tunnels.Ways) | (nil, Failure)
    local node, why = self:online()
    local tunnel = self.tunnel:network()
    local networks: mut {Router.Network} = {}
    local out = self:way_out() ~= ""
    if node ~= nil or out or (self:kept("tab.control") ~= "" and self:kept("tab.down") == "") then
      networks[1] = Router.tailnet{ node = node, suffix = self:kept("secret.suffix"), away = why, exit = out }
    end
    -- Last, so that a tunnel for everything goes before an exit node.
    if tunnel ~= nil then networks[#networks + 1] = tunnel end
    if node == nil and #networks == 0 then return nil, why end
    return Tunnels.ways(networks, node)
  end

  --- Tells the page that the node is up, and keeps what its tailnet's names end in, which a start with no network knows by.
  function risen(self, node: Tailnet.Node)
    self.login = ""
    local status = node:status()
    local me = if status ~= nil then status.self else nil end
    if me ~= nil then local _, _ = self.keys:write("secret.suffix", Ways.suffix(me.dns_name)) end
    self:event("up", {})
  end

  --- Which way leads to `host`: `node`, the tailnet, the WireGuard tunnel and what an exit node carries, or `browser`, a public site. What a
  --- model's `agent` runs has the browser's way alone, exit node or not; so have the companies whose keys go there, and
  --- `git` with a token for GitHub. It fails where the store cannot be read, as the host may be a private one.
  function way(self, host: string, agent: boolean, git: boolean): (string) | (nil, Failure)
    if Ways.company(host) then return "browser" end
    if git and host == "api.github.com" and self:kept("secret.github") ~= "" then
      return "browser"
    end
    local held: mut {string: string} = {}
    for _, name in ipairs({ "tab.control", "secret.suffix", "tab.down", "tab.exit", "wireguard.on", "wireguard.config" }) do
      local got, why = self.keys:read(name)
      if got == nil then return nil, why end
      held[name] = words(got)
    end
    if Ways.own(host, if held["tab.control"] ~= "" then held["secret.suffix"] or "" else "" end) then
      return "node"
    end
    local ways, _ = self:ways()
    if ways == nil then return "browser" end
    -- The names that an agent asks for do not go into the tunnel, whose DNS would hear and answer them.
    local led = ways.router:way(host, { quiet = agent })
    return if led.own or (led.network ~= nil and not agent) then "node" else "browser" end
  end

  --- Has the browser send a request of the tab's own.
  function browse(self, method: string, url: string, how: HttpClient.RequestOptions): (HttpClient.Reply) | (nil, Failure)
    local headers: mut {string: Json.Value} = {}
    for name, value in pairs(how.headers or {}) do
      if value is string then headers[name] = value end
    end
    local got, why = self:question("web", { method = method, url = url, headers = headers, body = if how.body is string then how.body else "" end })
    if got == nil then return nil, why end
    return { status = Json.integer_of(got["status"]) or 0, headers = {}, body = Json.string_of(got["body"]) or "" }
  end

  --- What this desktop has at the server that keeps it for the person's other devices.
  function store(self): Stored.Store
    local there = self.stored
    if there ~= nil then return there end
    -- Opened when it is asked for: what it brings is not to hold up a start.
    local Store = require("cmd.cosmic.tabos.store")
    local made = Store.of(self.keys, self.files, DATA, "/tmp", Env.get("TAB_STORE") or Store.ORIGIN,
      function(method: string, url: string, headers: {string: string}, body: string): (Stored.Reply) | (nil, Failure)
        local heads: mut {string: Json.Value} = {}
        for name, value in pairs(headers) do
          heads[name] = value
        end
        local got, why = self:question("web", { method = method, url = url, headers = heads, body = Codec.base64(body), bytes = true, raw = true })
        if got == nil then return nil, why end
        local bytes, bad = Codec.unbase64(Json.string_of(got["body"]) or "")
        if bytes == nil then return nil, bad end
        return { status = Json.integer_of(got["status"]) or 0, body = bytes }
      end)
    self.stored = made
    return made
  end

  --- What a text means that the page was given: of the whole `text`, or of the text `before` and `after` a place, where it was
  --- clicked. For a `tap`, the lines that a phone offers for it.
  function meant(self, what: string, ask: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    local list, why = self.files:list()
    if list == nil then return nil, why end
    local paths: mut {string} = {}
    for i, f in ipairs(list) do
      paths[i] = f.path
    end
    local at, text = ask["at"], ask["text"]
    if not (at is string) then return nil, Failure.new(what .. " takes a directory") end
    local Meant = require("cmd.cosmic.tabos.meant")
    local got: Meant.Target? = nil
    if text is string then
      got = Meant.ruled(self.rules, "", text, true, paths) or Meant.named(text, at, paths, ask["home"] == true)
    else
      local before, after = ask["before"], ask["after"]
      if not (before is string) or not (after is string) then
        return nil, Failure.new(what .. " takes the text around a place")
      end
      local spot: Meant.Spot = { before = before, after = after, at = at }
      if what == "tap" then
        local line, now = ask["line"], ask["now"]
        if not (line is string) or not (now is string) then
          return nil, Failure.new("tap takes a line and the directory of the prompt")
        end
        local offer = require("cmd.cosmic.tabos.tap").offer({ spot = spot, line = line, at = now }, paths, Meant.ruled(self.rules, before, after, false, paths))
        if offer == nil then return { lines = Json.array({}) } end
        return { word = offer.word, lines = Json.array(offer.lines), left = offer.left, right = offer.right }
      end
      got = Meant.ruled(self.rules, before, after, false, paths) or Meant.find(spot, paths)
    end
    if got == nil then return {} end
    local told: mut {string: Json.Value} = { kind = got.kind, to = got.to, left = got.left, right = got.right }
    local line, column = got.line, got.column
    if line ~= nil then told["line"] = line end
    if column ~= nil then told["column"] = column end
    if got.ruled == true then told["ruled"] = true end
    return told
  end

  --- The piece that a press on what is selected in the page selects next. The text is `before`, what is selected, in two parts, `left` and `right` of the
  --- place of the press, and `after`. The piece is a pair of lengths from the start of all four, as JavaScript counts them. With `less` it is the next smaller one, and
  --- the answer has what the place names too.
  function sizes_of(self, ask: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    local before, left, right, after = ask["before"], ask["left"], ask["right"], ask["after"]
    if not (before is string) or not (left is string) or not (right is string) or not (after is string) then
      return nil, Failure.new("sizes takes the texts before, left, right and after")
    end
    local Pieces = require("cmd.cosmic.tabos.pieces")
    local text = before .. left .. right .. after
    local start, stop, at, prose = #before + 1, #before + #left + #right, #before + #left + 1, ask["prose"] == true
    local less = ask["less"] == true
    local got = if less then Pieces.less(self.sizes, text, start, stop, at, prose) else Pieces.next(self.sizes, text, start, stop, at, prose) end
    local out: mut {string: Json.Value} = {}
    if less then out["name"] = Pieces.named(text, at) or "" end
    if got ~= nil then
      out["piece"] = Json.array({ Pieces.units(text:sub(1, got.start - 1)), Pieces.units(text:sub(1, got.stop)) })
    end
    return out
  end

  --- The blocks and the lines of a text of the page, one of which is lit: where each begins and ends, one after another, as JavaScript counts. In `prose` the lines are
  --- sentences, and each line of a table, by the name of its file, is a block.
  function lit(self, ask: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    local text, name = ask["text"], Json.string_of(ask["name"]) or ""
    if not (text is string) then return nil, Failure.new("lit takes a text") end
    local Pieces = require("cmd.cosmic.tabos.pieces")
    local function places(pieces: {Pieces.Piece}): {Json.Value}
      local out: mut {Json.Value} = {}
      local byte, units = 0, 0
      for _, piece in ipairs(pieces) do
        for _, to in ipairs({ piece.start - 1, piece.stop }) do
          units = if to < byte then Pieces.units(text:sub(1, to)) else units + Pieces.units(text:sub(byte + 1, to)) end
          byte = to
          out[#out + 1] = units
        end
      end
      return out
    end
    local prose = ask["prose"] == true
    return {
      blocks = Json.array(places(Pieces.blocks(self.sizes, text, prose, name:find("%.[ct]sv$") ~= nil))), lines = Json.array(places(Pieces.lines(text, prose))),
    }
  end

  --- Saves what changed, where the desktop is stored. Where another device saved since, the page asks the person which one goes on, and
  --- nothing is saved until then.
  function save(self)
    if self.split or self:kept("store.on") == "" then return end
    local Store = require("cmd.cosmic.tabos.store")
    local newer: Stored.Save? = nil
    local saved, why = Store.save(self:store(), false)
    if saved ~= nil then newer = saved.newer end
    if saved ~= nil and newer == nil and self.unsure then
      local news, bad = Store.look(self:store())
      if news == nil then
        if self.unsaved == "" then
          self:event("log", { text = "The store does not answer: " .. bad.message })
        end
        self.unsaved = bad.message
        return
      end
      newer = news.newer
    end
    if saved == nil then
      if self.unsaved == "" then
        self:event("log", { text = "The desktop was not saved in the store: " .. why.message })
      end
      self.unsaved = why.message
      return
    end
    self.unsaved, self.unsure = "", false
    if newer ~= nil and not self.split then
      self.split = true
      self:event("store", {})
    end
  end

  --- What the page asks of the store by itself. `id`: the short name of the desktop, stored or not. `stands`: whether the desktop is `stored`, and is `on`: its passkey opens it. `feedback`: what one is told of feedback, and of an invite that was asked for. `look`: whether another device saved since, when, and whether something changed here. `save`: saves
  --- what changed. `settle`: `theirs` goes on, or this one. `stay`: a `settle` that has not ended changes nothing, and `stopped` is
  --- whether there was one. `door`: the passkey of `secret` opens it too, and `due` comes before
  --- that passkey locks this tab. What the person is to be told is `said`, which a `settle` before a `reload` leaves for the `look` after it.
  function keep(self, ask: Ask): (Ask) | (nil, Failure)
    local what = ask["what"]
    if what == "id" then
      local id, why = require("cmd.cosmic.tabos.carry").id(self.keys)
      if id == nil then return nil, why end
      return { on = self:kept("store.on") ~= "", id = id }
    end
    if what == "feedback" then
      -- Every start asks this. A desktop that never asked for an invite loads nothing for it: a part of cosmic that cannot load ends the node.
      if self:kept("store.on") == "" and self:kept("store.ask") == "" then return { on = false } end
      local said, why = require("cmd.cosmic.tabos.feedback").news(self:store())
      if said == nil then return nil, why end
      return { on = self:kept("store.on") ~= "", said = said }
    end
    if self:kept("store.on") == "" then return { on = false } end
    if what == "stands" then return { on = self:kept("store.due") == "", stored = true } end
    if what == "save" then
      self:save()
      return { on = true }
    end
    local Store = require("cmd.cosmic.tabos.store")
    if what == "look" then
      local news, why = Store.look(self:store())
      if news == nil then
        -- The next save finds it again, and has the page ask.
        self.split, self.unsure = false, true
        return nil, why
      end
      local said, why2 = Store.said(self:store(), false)
      if said == nil then return nil, why2 end
      local newer = news.newer
      self.split = newer ~= nil
      if newer == nil then return { on = true, said = said } end
      return { on = true, newer = true, at = newer.at, changed = news.changed, said = said }
    elseif what == "door" then
      local secret = Codec.unbase64(Json.string_of(ask["secret"]) or "")
      if secret == nil or #secret ~= 32 then
        return nil, Failure.new("a door takes a passkey's secret")
      end
      local ok, why = Store.door(self:store(), secret)
      if ok == nil then return nil, why end
      ok, why = Store.called(self:store(), Json.string_of(ask["title"]) or "")
      if ok == nil then return nil, why end
      return { on = true }
    end
    if what == "stay" then
      return { on = true, stopped = Store.stay(self:store()) }
    elseif what == "due" then
      local ok, why = Store.due(self:store())
      if ok == nil then return nil, why end
      return { on = true }
    end
    local theirs = ask["theirs"] == true
    local aside, why = Store.settle(self:store(), theirs, (if theirs then "before-" else "elsewhere-" end) .. (Json.string_of(ask["stamp"]) or ""))
    self.split, self.unsure = false, aside == nil
    if aside == nil then return nil, why end
    local said, why2 = Store.said(self:store(), ask["reload"] == true)
    if said == nil then return nil, why2 end
    if theirs then self.story = Story.open(self.keys, self.files) end
    self:event("files", {})
    return { on = true, said = said, aside = Json.array(table.move(aside.paths, 1, #aside.paths, 1, {})) }
  end

  --- The words of `sound`, which the page recorded in the form `kind`: by the first company that hears and has a key here.
  function hear(self, sound: string, kind: string): (Ask) | (nil, Failure)
    local Hear = require("cmd.cosmic.tabos.hear")
    for _, one in ipairs(Hear.COMPANIES) do
      local key = self:kept("secret." .. one.id)
      if key ~= "" then
        local request, why = Hear.request(one.id, key, kind, sound)
        if request == nil then return nil, why end
        local headers: mut {string: Json.Value} = {}
        for name, value in pairs(request.headers) do
          headers[name] = value
        end
        local got, failed = self:question("web", { method = "POST", url = request.url, headers = headers, body = request.body, bytes = true })
        if got == nil then return nil, failed end
        local text, unheard = Hear.words(one.name, Json.integer_of(got["status"]) or 0, Json.string_of(got["body"]) or "")
        if text == nil then return nil, unheard end
        return { text = text }
      end
    end
    return nil, Failure.new("Claude's models do not hear: sign in with OpenRouter, or add a key of OpenAI")
  end

  --- The page where a person signs in to OpenRouter.
  function sign_in(self): (string) | (nil, Failure)
    -- Opened when one signs in: what it brings is not to hold up a start.
    local Pkce, OpenRouterSignIn = require("cosmic.oauth").pkce, require("cosmic.agent.openrouter_sign_in")
    -- A page that is open in another terminal, or a code that failed, goes on with the same: the last one is good for all.
    local held = self.pkce
    if held ~= nil then return OpenRouterSignIn.url(held.challenge, "cosmic in a tab") end
    local pkce, why = Pkce()
    if pkce == nil then return nil, why end
    self.pkce = pkce
    return OpenRouterSignIn.url(pkce.challenge, "cosmic in a tab")
  end

  --- Does the words of a command of the terminal that is the tab's own work, which the page knows by the number `talk`, typed in the folder `cwd`.
  function command(self, ask: Ask): (Ask) | (nil, Failure)
    local number = Json.integer_of(ask["talk"]) or 0
    -- Opened when one is asked for, as the desktop's server is.
    local talk = require("cmd.cosmic.tabos.talk").new(function(what: string, with: Ask): (Ask) | (nil, Failure)
      return self:question("talk", { talk = number, what = what, with = with })
    end)
    local typed: mut {string} = {}
    for _, word in ipairs(Json.array_of(ask["words"]) or {}) do
      typed[#typed + 1] = Json.string_of(word) or ""
    end
    local verb, rest = typed[1] or "", table.move(typed, 2, #typed, 1, {})
    local page = Json.string_of(ask["page"]) or ""
    local text, why: string?, Failure? = nil, nil
    if verb == "wireguard" then
      local TunnelCommand = require("cmd.cosmic.tabos.tunnel_command")
      local cwd = Json.string_of(ask["cwd"]) or ""
      text, why = TunnelCommand.run(self.tunnel, { words = rest, origin = Json.string_of(ask["origin"]) or "", talk = talk,
        leaves = function(): (true) | (nil, Failure)
          self.sites:clear()
          return talk:does("leave")
        end,
        file = function(name: string): (string) | (nil, Failure)
          local real, unread = self.files:real(TunnelCommand.path(name, cwd))
          if real == nil then return nil, unread end
          local body, _ = self.files:read(real)
          if body == nil then return nil, Failure.new("no such file: " .. name) end
          return body
        end })
    elseif verb == "store" then
      text, why = require("cmd.cosmic.tabos.store_command").run(self:store(), { words = rest, talk = talk, stamp = Json.string_of(ask["stamp"]) or "", written = Json.string_of(ask["written"]) }, self.unsaved, self.split)
    elseif verb == "feedback" then
      text, why = require("cmd.cosmic.tabos.feedback").run(self:store(), { words = rest, talk = talk, written = Json.string_of(ask["written"]),
        about = "cosmic " .. (require("cmd.cosmic.version").build_name() or "of no release") .. (if page ~= "" then ", page " .. page else "" end) .. ", " .. (Json.string_of(ask["browser"]) or "") })
    elseif require("cmd.cosmic.tabos.keeping").has(verb) then
      text, why = require("cmd.cosmic.tabos.keeping").run({ words = typed, by_hand = ask["by_hand"] == true, talk = talk })
    else
      text, why = require("cmd.cosmic.tabos.commands").run(self:state((Json.string_of(ask["origin"]) or "") .. "/"), { words = typed, page = page, talk = talk })
    end
    if text == nil then return nil, why end
    return { text = text }
  end

  --- What `cosmic status` and its like have of this tab, whose page is at `site`.
  function state(self, site: string): Commands.Desk
    return { read = function(name: string): string
      return self:kept(name)
    end,
      write = function(name: string, value: string): (true) | (nil, Failure)
        return self.keys:write(name, value)
      end,
      status = function(): (Ask) | (nil, Failure) return self:status() end,
      serve = function(on: boolean): (true) | (nil, Failure) return self:serve_for(on) end,
      joining = function(): string? return if self.node ~= nil then self.login else nil end end,
      tunnel = function(): string?
        local s = self.tunnel:status()
        if not s.kept then return nil end
        return if not s.wanted then "down" elseif s.up then "up" else "not up" .. (if s.why ~= "" then ": " .. s.why else " yet" end) end
      end,
      trouble = function(): string
        return if self.split then "another device saved since" else self.unsaved end
      end,
      id = function(): (string) | (nil, Failure)
        return require("cmd.cosmic.tabos.carry").id(self.keys)
      end,
      build = function(): string? return require("cmd.cosmic.version").build_name() end,
      page = function(): (HttpClient.Reply) | (nil, Failure)
        local got, why = self:question("web", { method = "GET", url = site, cache = "no-cache" })
        if got == nil then return nil, why end
        return { status = Json.integer_of(got["status"]) or 0, headers = {}, body = Json.string_of(got["body"]) or "" }
      end,
      tunneled = function(): boolean return self.tunnel:carries_all() end,
      sign_in = function(): (string) | (nil, Failure) return self:sign_in() end,
      signed_in = function(pasted: string): (string) | (nil, Failure)
        local OpenRouterSignIn = require("cosmic.agent.openrouter_sign_in")
        local pkce = self.pkce
        if pkce == nil and pasted:sub(1, 3) ~= "sk-" then
          return nil, Failure.new("another terminal signed in meanwhile: ask for a new code with `cosmic key openrouter`")
        end
        local got, why = OpenRouterSignIn.key(pasted, if pkce ~= nil then pkce.verifier else "" end, { timeout_ns = Clock.seconds(30),
          request = function(method: string, url: string, how: HttpClient.RequestOptions): (HttpClient.Reply) | (nil, Failure)
            return self:browse(method, url, how)
          end })
        if got == nil then return nil, why end
        self.pkce = nil
        return got
      end }
  end

  --- Begins or ends the tab's own site, and has the page show it.
  function serve_for(self, on: boolean): (true) | (nil, Failure)
    local ok, why = self:serve(on)
    if ok == nil then return nil, why end
    self:event("up", {})
    return true
  end

  --- The machines of the tailnet, or the exit node that still carries every site where this tab is not on one.
  function machines(self): Ask
    local me, _ = self:status()
    if me ~= nil then
      return { joined = true, exit = "", machines = Json.array(require("cmd.cosmic.tabos.commands").machines(me)) }
    end
    return { joined = false, exit = self:way_out(), machines = Json.array({}) }
  end

  --- The variables that a program is started with: the words that stand for the keys kept here.
  function env(self, git: boolean): Ask
    local out: mut {string: Json.Value} = {}
    for _, one in ipairs(Ways.COMPANIES) do
      if self:kept("secret." .. one.id) ~= "" then out[one.env] = one.stands end
    end
    if git and self:kept("secret.github") ~= "" then
      out["GITHUB_TOKEN"] = Ways.GITHUB
    end
    return out
  end

  --- Joins the tailnet as `ask` says, or as it was joined before.
  function join(self, ask: Ask): (Ask) | (nil, Failure)
    if self.node ~= nil then return nil, Failure.new("this tab has a node already") end
    local control, key, name = ask["control"], ask["control_key"], ask["name"]
    if not (control is string) or not (name is string) then
      return nil, Failure.new("join takes a control and a name")
    end
    local public: Key.Public? = nil
    if key is string then
      local read, why = TailKey.parse_public("machine", key)
      if read == nil then return nil, why end
      public = read
    end
    local auth = ask["auth_key"]
    -- By its address, which stays with the machine: another may take its name.
    local exit = self:kept("tab.exit_at")
    local node = Tailnet.new{ hostname = name, state = self.keys, control_url = control, control_key = public,
      auth_key = if auth is string then auth else "" end, derp_http = control:find("^http://") ~= nil,
      exit_node = if exit ~= "" then exit else nil end,
      on_login_url = function(url: string)
        self.login = url
        self:event("login", { url = url })
        if self.up then self:signed_in_again() end
      end,
      log = function(line: string) self:event("log", { text = line }) end }
    self.node, self.login = node, ""
    local _, _ = self.keys:write("tab.down", "")
    Poll.spawn(function()
      local ok, why = node:up(Clock.seconds(1800))
      if self.node ~= node then return end
      if ok == nil then
        node:close()
        self.node = nil
        self:event("down", { why = why.message })
        return
      end
      self.up = true
      local _, _ = self.keys:write("tab.control", control)
      local _, _ = self.keys:write("tab.name", name)
      if key is string then local _, _ = self.keys:write("tab.key", key) end
      local serve, _ = self.keys:read("tab.serve")
      if serve == "on" then local _, _ = self:serve(true) end
      self:risen(node)
    end)
    return {}
  end

  --- Has the machine `name` carry what goes to the internet, now and at the next join; "" for none.
  --- To have none takes no tailnet, which may not come back.
  function exit(self, name: string): (Ask) | (nil, Failure)
    local node, why = self:online()
    local address = ""
    if node ~= nil then
      local ok, why2 = node:use_exit_node(if name ~= "" then name else nil end)
      if ok == nil then return nil, why2 end
      address = if name ~= "" then node:lookup(name) or name else "" end
    elseif name ~= "" then
      return nil, why
    elseif self.node ~= nil then
      local _, _ = self.node!:use_exit_node(nil)
    end
    for key, value in pairs({ ["tab.exit"] = name, ["tab.exit_at"] = address }) do
      local kept, why3 = self.keys:write(key, value)
      if kept == nil then return nil, why3 end
    end
    return {}
  end

  --- The machine that carries what the tailnet does not have, "" for none: also while it is away, or this tab is not on
  --- its tailnet yet, so that nothing goes another way meanwhile.
  function way_out(self): string
    if self:kept("tab.down") ~= "" then return "" end
    return self:kept("tab.exit")
  end

  --- Tells the page once a node whose key had expired is approved again.
  function signed_in_again(self)
    Poll.spawn(function()
      while Clock.sleep(Clock.seconds(2)) do
        local node = self.node
        if node == nil then return end
        local status = node:status()
        if status ~= nil and status.backend_state == "Running" then
          self:risen(node)
          return
        end
      end
    end)
  end

  --- Closes the node, and forgets its keys.
  function leave(self): (Ask) | (nil, Failure)
    local _, _ = self:serve(false)
    local node = self.node
    self.node, self.up = nil, false
    if node ~= nil then node:close() end
    self.sites:clear()
    local ok, why = self.keys:forget()
    -- The next tailnet has its own names.
    if ok ~= nil then ok, why = self.keys:write("secret.suffix", "") end
    self.sites = Sites.open(self.keys, self.sites.ca)
    if ok == nil then return nil, why end
    return {}
  end

  function status(self): (Ask) | (nil, Failure)
    local node, why = self:online()
    if node == nil then return nil, why end
    local status, why2 = node:status()
    if status == nil then return nil, why2 end
    local peers: mut {Json.Value} = {}
    for _, p in ipairs(status.peers) do
      local user = status.users[p.user_id]
      peers[#peers + 1] = { name = p.host_name, dns = p.dns_name, os = p.os, online = p.online, address = p.addresses[1] or "",
        exit = if p.exit_node then "used" elseif p.exit_node_option then "offered" else "" end,
        user = if user ~= nil then user.login_name else "" end }
    end
    local services: mut {Json.Value} = {}
    for i, name in ipairs(self:services()) do
      services[i] = { name = name:match("^[^.]+") or name, dns = name, address = node:lookup(name) or "" }
    end
    local me = status.self
    local exit, exit_why = self:kept("tab.exit"), ""
    if exit ~= "" then
      local found, lost = node:exit_node()
      if found == nil then
        exit_why = lost.message
      elseif found.online == false then
        exit_why = "it is offline"
      end
    end
    return { exit = exit, exit_why = exit_why, name = if me ~= nil then me.host_name else "" end, dns = if me ~= nil then me.dns_name else "" end,
      address = status.addresses[1] or "", peers = Json.array(peers), services = Json.array(services), serving = self.site ~= nil }
  end

  --- The whole names of the tailnet's Services. A Tailscale Service has a name in the tailnet's DNS and no machine of its own.
  function services(self): {string}
    local node, _ = self:online()
    local map = if node ~= nil then node:netmap() else nil end
    local dns = if map ~= nil then map.dns else nil end
    local out, seen: mut {string}, mut {string: boolean} = {}, {}
    for _, one in ipairs((if dns ~= nil then Json.array_of(dns["ExtraRecords"]) else nil end) or {}) do
      local name = (Json.string_of((Json.object_of(one) or {})["Name"]) or ""):lower():gsub("%.$", "")
      if name ~= "" and not (seen[name] == true) then
        seen[name] = true
        out[#out + 1] = name
      end
    end
    return out
  end

  --- The addresses to try for `typed`, which has no scheme ([`Ways.sites`]).
  function sites_of(self, typed: string): {string}
    local host = Ways.host(typed)
    local service = false
    for _, name in ipairs(self:services()) do
      if name == host or name:match("^[^.]+") == host then service = true end
    end
    -- What an exit node or the tunnel carries, and what is no one's but the public's: a name of the tailnet's or the tunnel's may have no https.
    local ways, _ = self:ways()
    local led = if ways ~= nil then ways.router:way(host) else nil end
    local public = led ~= nil and led.network ~= nil and not led.own and not Ways.own(host, self:kept("secret.suffix"))
    return Ways.sites(typed, service, public)
  end

  --- Reads a site's answer as it comes, in events.
  function stream(self, ask: Ask): (Ask) | (nil, Failure)
    local ways, why = self:ways()
    if ways == nil then return nil, why end
    local wanted, bad = asked(ask)
    if wanted == nil then return nil, bad end
    local res, failed = self.sites:open(ways, wanted, HttpClient.FOREVER)
    if res == nil then return nil, failed end
    self.dialed = self.dialed + 1
    local number = self.dialed
    self.streams[number] = res
    Poll.spawn(function()
      while self.streams[number] == res do
        local piece, _ = res:read()
        if piece == nil or piece == false then break end
        self:event("piece", { stream = number, body = Codec.base64(piece) })
      end
      self.streams[number] = nil
      local _, _ = res:close()
      self:event("piece", { stream = number })
    end)
    return { status = res.status, type = res.headers["content-type"] or "", stream = number }
  end

  --- Answers one connection to the tab's own site: a file, or the list of them.
  function answer(self, conn: Net.Conn)
    -- One wait for the whole head, or a byte at a time would hold the connection for hours.
    local deadline = Clock.deadline(WAIT)
    local head = ""
    while head:find("\r\n\r\n", 1, true) == nil and #head < 16384 do
      conn:set_timeout(Clock.left(deadline))
      local more = conn:read()
      if more == nil or more == false then return end
      head = head .. more
    end
    conn:set_timeout(WAIT)
    local path = head:match("^GET /([^ ?]*)[^ ]* HTTP/1") or ""
    local status, kind, body = "200 OK", "text/html; charset=utf-8", ""
    if head:match("^GET ") == nil then
      status, kind, body = "405 Method Not Allowed", "text/plain", "only GET\n"
    elseif path == "" then
      local rows: mut {string} = {}
      for _, f in ipairs(assert(self.files:list())) do
        if hidden(f.path) then continue end
        local name = f.path:gsub("[&<>\"]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" })
        rows[#rows + 1] = ('<li><a href="/%s">%s</a> %d bytes'):format(Url.escape(f.path), name, f.size)
      end
      body = "<!doctype html><meta name=viewport content='width=device-width'><title>a browser tab</title><h1>Files in a browser tab</h1><ul>" .. table.concat(rows) .. "</ul>"
    else
      local name, _ = Url.unescape(path)
      local real: string? = nil
      if name ~= nil and not hidden(name) then real = self.files:real(plain(name)) end
      -- A link may lead to a file that is not shown.
      local data, type_or_why = self.files:read(if real ~= nil and not hidden(real) then real else "" end)
      if data ~= nil then
        body, kind = data, type_or_why
      else
        status, kind, body = "404 Not Found", "text/plain", "no such file\n"
      end
    end
    local _, _ = conn:write(("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"):format(status, kind, #body) .. body)
    local peer = conn:peer()
    self:event("log", { text = ("%s asked for /%s"):format(if peer ~= nil then peer.host or "?" else "?" end, path) })
  end

  --- Begins or ends the tab's own site at port 80.
  function serve(self, on: boolean): (true) | (nil, Failure)
    local site = self.site
    if not on then
      self.site = nil
      if site ~= nil then local _, _ = site:close() end
      local _, _ = self.keys:write("tab.serve", "off")
      return true
    end
    if site ~= nil then return true end
    local node, why = self:online()
    if node == nil then return nil, why end
    local listener, why2 = node:listen(80)
    if listener == nil then return nil, why2 end
    self.site = listener
    local _, _ = self.keys:write("tab.serve", "on")
    Poll.spawn(function()
      while self.site == listener do
        local conn = listener:accept()
        if conn == nil then break end
        Poll.spawn(function()
          -- What a peer sends never ends the program.
          local ok, broke = pcall(self.answer, self, conn)
          if not ok then self:event("log", { text = tostring(broke) }) end
          local _, _ = conn:close()
        end)
      end
    end)
    return true
  end

  --- Dials a machine of the tailnet for a program: the connection's number. What it sends arrives in events.
  --- With `tls` the node speaks TLS to the machine, and the program does not. It goes the way that [`way`] says for
  --- `agent` and `git`, or nowhere: the browser's own way is https alone, and the page takes that.
  function dial(self, host: string, port: integer, tls: boolean, agent: boolean, git: boolean): (Ask) | (nil, Failure)
    local led, lost = self:way(host, agent, git)
    if led == nil then return nil, lost end
    if led == "browser" then
      return nil, Failure.new(("%s:%d: a web page reaches the public by https alone"):format(host, port))
    end
    local ways, why = self:ways()
    if ways == nil then return nil, why end
    if tls then host = ways:full(host) end
    local conn, why2 = ways.router:dial(host, port, WAIT)
    if conn == nil then return nil, why2 end
    if tls then
      local client, why3 = Tls.client({ classical = true, ca = if self.sites.ca ~= "" then self.sites.ca else nil end })
      if client == nil then return nil, why3 end
      local secured, why4 = conn:start_tls(client, host)
      if secured == nil then
        local _, _ = conn:close()
        return nil, why4
      end
    end
    self.dialed = self.dialed + 1
    local number = self.dialed
    self:holds(number, conn)
    return { conn = number }
  end

  --- Keeps `conn` for a program, by `number`. What it sends arrives in events.
  --- Whoever calls this answers with the number before it waits for anything: the page drops what comes before that.
  function holds(self, number: integer, conn: Net.Conn)
    self.conns[number] = conn
    Poll.spawn(function()
      while self.conns[number] == conn do
        local data, why3 = conn:read()
        if data == nil then
          self:event("conn", { conn = number, why = why3.message })
          break
        end
        if data == false then
          self:event("conn", { conn = number })
          break
        end
        self:event("conn", { conn = number, body = Codec.base64(data) })
      end
    end)
  end

  --- Listens on `port` of this machine of the tailnet: the number of the connection that [`called`] makes of it.
  function listen(self, port: integer): (Ask) | (nil, Failure)
    local node, why = self:online()
    if node == nil then return nil, why end
    local listener, why2 = node:listen(port)
    if listener == nil then return nil, why2 end
    self.dialed = self.dialed + 1
    self.listeners[self.dialed] = listener
    return { conn = self.dialed }
  end

  --- Has the connection `number` be that of the first machine that calls, and listens no more.
  function called(self, number: integer): (Ask) | (nil, Failure)
    local listener = self.listeners[number]
    if listener == nil then return nil, Failure.new("nothing listens") end
    local conn, why = listener:accept()
    local waited = self.listeners[number] == listener
    self.listeners[number] = nil
    if waited then local _, _ = listener:close() end
    if conn == nil then return nil, why end
    if not waited then
      local _, _ = conn:close()
      return nil, Failure.new("it is closed")
    end
    self:holds(number, conn)
    return {}
  end

  --- Writes `body` to a program's connection, or closes it where there is none.
  function send_on(self, number: integer, body?: string): (Ask) | (nil, Failure)
    local listener = self.listeners[number]
    if listener ~= nil and body == nil then
      self.listeners[number] = nil
      local _, _ = listener:close()
    end
    local conn = self.conns[number]
    if conn == nil then return {} end
    if body == nil then
      self.conns[number] = nil
      local _, _ = conn:close()
      return {}
    end
    local ok, why = conn:write(body)
    if ok == nil then return nil, why end
    return {}
  end

  --- Has the page do `what` for the agent `agent`: its answer. The page asks the person where it must, answers each
  --- question, and gives up those of an agent that ended.
  function ask_page(self, agent: integer, what: string, with: Ask): (Ask) | (nil, Failure)
    return self:question("desk", { agent = agent, what = what, with = with })
  end

  --- Tells the page `event` with `more`, which it answers.
  function question(self, event: string, more: mut {string: Json.Value}): (Ask) | (nil, Failure)
    self.questions = self.questions + 1
    local number = self.questions
    local question: Asked = {}
    self.asked[number] = question
    more["ask"] = number
    self:event(event, more)
    while question.value == nil and question.why == nil do
      local ok, why = self.answers:wait()
      if ok == nil then
        self.asked[number] = nil
        return nil, why
      end
    end
    self.asked[number] = nil
    local value = question.value
    if value == nil then return nil, Failure.new(question.why or "no answer") end
    return value
  end

  --- Answers `line`, a message of the agent `agent` to the desktop's server; no line ends that server.
  function desktop(self, agent: integer, line?: string): Ask
    -- Opened when an agent asks: what it brings is not to hold up a start.
    local DesktopServer = require("cmd.cosmic.tabos.desktop")
    if line == nil then
      self.agents[agent] = nil
      return {}
    end
    local server = self.agents[agent]
    if server == nil then
      server = DesktopServer.new(function(what: string, with: Ask): (Ask) | (nil, Failure)
        return self:ask_page(agent, what, with)
      end)
      self.agents[agent] = server
    end
    return { line = DesktopServer.answer(server, line) }
  end

  --- Closes the node and goes on without one; the next join is the same machine again.
  --- `again` where that join follows at once: the tab still counts as on its tailnet, and what an exit node carries
  --- goes no other way meanwhile.
  function down(self, again: boolean): (Ask) | (nil, Failure)
    local node = self.node
    if node == nil then return nil, Failure.new("this tab is not on a tailnet") end
    local site = self.site
    self.site, self.node, self.up = nil, nil, false
    if site ~= nil then local _, _ = site:close() end
    node:close()
    if not again then
      local ok, why = self.keys:write("tab.down", "yes")
      if ok == nil then return nil, why end
    end
    self:event("down", { why = "" })
    return {}
  end

  --- What `saved` is for the page, which hears of a change also where it comes from here.
  function told(self, saved: Home.Saved): Ask
    self:event("files", {})
    local function strings(list: {string}): Json.Value
      return Json.array(table.move(list, 1, #list, 1, {}))
    end
    local lost: mut {Json.Value} = {}
    for i, one in ipairs(saved.lost) do
      lost[i] = { path = one.path, why = one.why }
    end
    local out: mut {string: Json.Value} = { at = saved.at, changed = strings(saved.changed), theirs = strings(saved.theirs), lost = Json.array(lost) }
    local agent = saved.agent
    if agent ~= nil then out["agent"] = agent end
    return out
  end

  --- What the tab measured of itself. It is opened after the first prompt, which so waits for none of it.
  function measures(self): Measure.Measures
    local there = self.measured
    if there ~= nil then return there end
    local made = require("cmd.cosmic.tabos.measure").at(DATA)
    self.measured = made
    return made
  end

  --- Does what `ask` asks, and notes how long that took.
  function timed(self, ask: Ask): (Ask) | (nil, Failure)
    local began, name = Clock.monotonic_ns(), Json.string_of(ask["do"]) or ""
    local ok, done, why = pcall(self.act, self, ask)
    -- Nobody may ever ask for them. A command waits for the person, so its time says nothing.
    if name ~= "measured" and name ~= "command" and #self.took < TOOK_MOST then
      local one: Measure.Took = { name = name, ms = (Clock.monotonic_ns() - began) / 1000000, ok = ok and done ~= nil }
      self.took[#self.took + 1] = one
    end
    if not ok then return nil, Failure.new(tostring(done)) end
    if done == nil then return nil, why! end
    return done
  end

  --- Makes a cosmic with all that is kept here in it, `cosmic` in the directory `work`, where the page put its `launcher` and its
  --- database `cosmic.db`: the key that opens it.
  function download(self, work: string): (Ask) | (nil, Failure)
    -- Opened when one is asked for, as the desktop's server is.
    local Carry = require("cmd.cosmic.tabos.carry")
    local _ <close> = Defer.new(function()
      for _, name in ipairs({ "launcher", "cosmic.db" }) do
        local _, _ = Fs.remove(work .. "/" .. name)
      end
    end)
    local key, why = Carry.key()
    if key == nil then return nil, why end
    local id, why4 = Carry.id(self.keys)
    if id == nil then return nil, why4 end
    local sealed, why2 = Carry.sealed(DATA, work, key, id)
    if sealed == nil then return nil, why2 end
    local ok, why3 = Carry.program(work .. "/launcher", work .. "/cosmic.db", sealed, work .. "/cosmic")
    if ok == nil then
      local _, _ = Fs.remove(work .. "/cosmic")
      return nil, why3
    end
    return { key = key, file = work .. "/cosmic" }
  end

  --- Whether nothing is kept here yet, once what did not come whole is gone.
  function empty(self): (boolean) | (nil, Failure)
    local settled, why0 = Home.settle(self.keys, self.files)
    if settled == nil then return nil, why0 end
    for _, one in ipairs({ { db = self.keys.db, name = "keep" }, { db = self.files.db, name = "file" } }) do
      local rows, why = one.db:rows("SELECT 1 FROM " .. one.name .. " LIMIT 1")
      if rows == nil then return nil, why end
      if #rows > 0 then return false end
    end
    return true
  end

  --- Opens with `key` the desktop in the file `state.sealed` of the directory `work`, which `name` names, where nothing is kept
  --- yet. With no name it only tries the key, and says that desktop's id.
  function unpack(self, work: string, key: string, name?: string): (Ask) | (nil, Failure)
    local Carry = require("cmd.cosmic.tabos.carry")
    local path = work .. "/state.sealed"
    local sealed, why = Fs.read(path)
    if sealed == nil then return nil, why end
    local _, _ = Fs.remove(path)
    local empty, why2 = self:empty()
    if empty == nil then return nil, why2 end
    if not empty then return nil, Failure.new("this browser has a desktop here already") end
    if name == nil then
      local id, why4 = Carry.opens(sealed, key)
      if id == nil then return nil, why4 end
      return { id = id }
    end
    local ok, why3 = Carry.open(sealed, key, name, DATA, work)
    if ok == nil then return nil, why3 end
    self.story = Story.open(self.keys, self.files)
    self:event("files", {})
    return {}
  end

  --- Does what `ask` asks.
  function act(self, ask: Ask): (Ask) | (nil, Failure)
    local what = ask["do"]
    if what == "hello" then
      -- The companies whose models this tab holds a key for.
      local models: mut {Json.Value} = {}
      for _, one in ipairs(Ways.COMPANIES) do
        if self:kept("secret." .. one.id) ~= "" then models[#models + 1] = one.id end
      end
      return { control = self:kept("tab.control"), name = self:kept("tab.name"), control_key = self:kept("tab.key"), up = self.up, down = self:kept("tab.down") ~= "",
        models = Json.array(models), tunnel = { wanted = self.tunnel:wanted(), up = self.tunnel.tunnel ~= nil, all = self.tunnel:carries_all() } }
    elseif what == "down" then
      return self:down(ask["again"] == true)
    elseif what == "dial" then
      local host, port = ask["host"], ask["port"]
      if not (host is string) or not (port is integer) then
        return nil, Failure.new("dial takes a host and a port")
      end
      return self:dial(host, port, ask["tls"] == true, ask["agent"] == true, ask["git"] == true)
    elseif what == "listen" then
      local port = ask["port"]
      if not (port is integer) then return nil, Failure.new("listen takes a port") end
      return self:listen(port)
    elseif what == "called" then
      local number = ask["conn"]
      if not (number is integer) then return nil, Failure.new("called takes a connection") end
      return self:called(number)
    elseif what == "send" then
      local number, body = ask["conn"], ask["body"]
      if not (number is integer) then return nil, Failure.new("send takes a connection") end
      return self:send_on(number, if body is string then Codec.unbase64(body) else nil end)
    elseif what == "desktop" then
      local agent, line = ask["agent"], ask["line"]
      if not (agent is integer) then return nil, Failure.new("desktop takes an agent") end
      return self:desktop(agent, if line is string then line else nil end)
    elseif what == "talked" then
      return { text = require("cmd.cosmic.tabos.desktop").talked(Json.array_of(ask["lines"]) or {}) }
    elseif what == "said" then
      local kind, body = ask["type"], ask["body"]
      if not (kind is string and body is string) then
        return nil, Failure.new("said takes a type and a body")
      end
      local text, why = require("cmd.cosmic.tabos.desktop").said(kind, body)
      if text == nil then return nil, why end
      return { text = text }
    elseif what == "line" then
      local text, folder, at = ask["words"], ask["folder"], ask["at"]
      if not (text is string and folder is string and at is string) then
        return nil, Failure.new("line takes words, a folder and where the prompt stands")
      end
      local line = require("cmd.cosmic.tabos.line").of(text, folder, at)
      return if line ~= nil then { line = line.text, runs = line.runs } else {} end
    elseif what == "layout" then
      -- Where the windows `spots` stand in columns.
      local width, height = ask["width"], ask["height"]
      if not (width is integer and height is integer) then
        return nil, Failure.new("layout takes a width and a height")
      end
      local spots: mut {Layout.Spot} = {}
      for _, row in ipairs(Json.array_of(ask["spots"]) or {}) do
        local one, wrong = Shape.record_of("cmd.cosmic.tabos.layout.Spot"):into(row)
        if one == nil then return nil, wrong end
        spots[#spots + 1] = one
      end
      local places: mut {Json.Value} = {}
      for _, at in ipairs(Layout.columns(width, height, spots)) do
        places[#places + 1] = { id = at.id, x = at.x, y = at.y, width = at.width, height = at.height, moved = at.moved }
      end
      return { places = Json.array(places) }
    elseif what == "row" then
      local commands = require("cmd.cosmic.tabos.line").row(Json.string_of(ask["tag"]) or "", Json.string_of(ask["file"]))
      return { commands = Json.array(commands) }
    elseif what == "settings" then
      -- The text of the settings `list`, or with a `text`, what that sets among them, or with `names`, what a new window of these names
      -- begins with: what the person's file of defaults gives it, and before that what was `chosen` for it, a value by its name.
      local list: mut {Settings.Setting} = {}
      for _, row in ipairs(Json.array_of(ask["list"]) or {}) do
        local one, wrong = Shape.record_of("cosmic.settings.Setting"):into(row)
        if one == nil then return nil, wrong end
        list[#list + 1] = one
      end
      local names: mut {string} = {}
      for _, name in ipairs(Json.array_of(ask["names"]) or {}) do
        if name is string then names[#names + 1] = name end
      end
      if #names > 0 then
        local found = self.files:read(DEFAULTS)
        local chosen = Json.object_of(ask["chosen"]) or {}
        local wanted: mut {Settings.Change} = {}
        local out, wrong: mut {Json.Value}, mut {Json.Value} = {}, {}
        local had: mut {string: boolean} = {}
        for name, value in pairs(chosen) do
          -- The app may have another now, or none of that name.
          if value is string and Settings.set(list, { { name = name, value = value } }) ~= nil then
            wanted[#wanted + 1] = { name = name, value = value }
            had[name] = true
          end
        end
        for _, one in ipairs(Settings.defaults(if found ~= nil then found else "" end, names)) do
          if had[one.name] == nil then
            -- Each by itself: one that is wrong takes no other with it.
            local set, why = Settings.set(list, { one })
            if set == nil then wrong[#wrong + 1] = why.message else wanted[#wanted + 1] = one end
          end
        end
        local set, why = Settings.set(list, wanted)
        if set == nil then return nil, why end
        for _, one in ipairs(set) do
          out[#out + 1] = { name = one.name, value = one.value }
        end
        return { changes = Json.array(out), wrong = Json.array(wrong) }
      end
      local text = Json.string_of(ask["text"])
      if text == nil then return { text = Settings.text(list) } end
      local changes, why = Settings.changes(list, text)
      -- The page tells the message alone, so the line goes in it.
      if changes == nil then return nil, Failure.new(tostring(why)) end
      local out: mut {Json.Value} = {}
      for i, one in ipairs(changes) do
        out[i] = { name = one.name, value = one.value }
      end
      return { changes = Json.array(out) }
    elseif what == "calls" then
      return { text = require("cmd.cosmic.tabos.desktop").calls() }
    elseif what == "answer" then
      local number, value, why = ask["ask"], Json.object_of(ask["value"]), ask["why"]
      local question = if number is integer then self.asked[number] else nil end
      if question ~= nil then
        question.value = value
        if value == nil then question.why = if why is string then why else "no answer" end end
        self.answers:wake()
      end
      return {}
    elseif what == "secret" then
      -- Of the page's own code alone: no program of the terminal can ask.
      local name, value = ask["name"], ask["value"]
      if not (name is string) then return nil, Failure.new("secret takes a name") end
      if value is string then
        local ok, why = self.keys:write("secret." .. name, value)
        if ok == nil then return nil, why end
        return {}
      end
      return { value = self:kept("secret." .. name) }
    elseif what == "download" then
      local work = ask["work"]
      if not (work is string) then return nil, Failure.new("download takes a directory") end
      return self:download(work)
    elseif what == "empty" then
      local empty, why = self:empty()
      if empty == nil then return nil, why end
      return { empty = empty }
    elseif what == "unpack" then
      local work, key, name = ask["work"], ask["key"], ask["name"]
      if not (work is string) or not (key is string) or not (name is string or name == nil) then
        return nil, Failure.new("unpack takes a directory, a key and maybe a name")
      end
      return self:unpack(work, key, name)
    elseif what == "store" then
      return self:keep(ask)
    elseif what == "story" then
      return self.story:act(ask)
    elseif what == "join" then
      return self:join(ask)
    elseif what == "leave" then
      return self:leave()
    elseif what == "status" then
      return self:status()
    elseif what == "localapi" then
      local LocalApi = require("cmd.cosmic.tabos.local_api")
      local request = ask["request"]
      if not (request is string) then return nil, Failure.new("localapi takes a request") end
      local node, why = self:online()
      return { reply = LocalApi.answer(request, if node ~= nil then LocalApi.of(node) else nil end,
        if why ~= nil then why.message else "" end) }
    elseif what == "fetch" then
      local ways, why = self:ways()
      if ways == nil then return nil, why end
      local wanted, bad = asked(ask)
      if wanted == nil then return nil, bad end
      local urls = if wanted.url:find("^%w+://") ~= nil then { wanted.url } else self:sites_of(wanted.url) end
      local reply, body, final, cookies, site, led = self.sites:fetch(ways, wanted, urls)
      if reply == nil then return nil, body end
      local headers: mut {string: Json.Value} = {}
      for name, value in pairs(reply.headers) do
        if name ~= "set-cookie" then headers[name] = value end
      end
      return { status = reply.status, type = reply.headers["content-type"] or "", url = final, body = Codec.base64(body),
        headers = headers, cookies = cookies, site = site, from = led, leads = Sites.leads(reply, final) or "" }
    elseif what == "stream" then
      return self:stream(ask)
    elseif what == "unstream" then
      local number = ask["stream"]
      local res = if number is integer then self.streams[number] else nil end
      if number is integer and res ~= nil then
        self.streams[number] = nil
        local _, _ = res:close()
      end
      return {}
    elseif what == "cookie" then
      -- One that a site's own script wrote.
      local url, line = ask["url"], ask["line"]
      if not (url is string) or not (line is string) then
        return nil, Failure.new("cookie takes a url and a line")
      end
      local parts, bad = Url.parse(url)
      if parts == nil then return nil, bad end
      self.sites:take(parts, (line:gsub("[\r\n]", "")), true)
      return {}
    elseif what == "markdown" then
      local text = ask["text"]
      if not (text is string) then return nil, Failure.new("markdown takes a text") end
      return { html = Html.raw(Markdown.html(text)) }
    elseif what == "marks" then
      return require("cmd.cosmic.tabos.marks").answer(ask)
    elseif what == "highlight" then
      local text, name = ask["text"], ask["name"]
      if not (text is string) or not (name is string) then
        return nil, Failure.new("highlight takes a text and a name")
      end
      local language = Highlight.language(name)
      if language == nil then return {} end
      local spans: mut {Json.Value} = {}
      for _, span in ipairs(Highlight.spans(text, language)) do
        spans[#spans + 1] = span.offset
        spans[#spans + 1] = span.length
        spans[#spans + 1] = span.kind
      end
      return { spans = Json.array(spans) }
    elseif what == "command" then
      return self:command(ask)
    elseif what == "wireguard cancel" then
      self.tunnel:cancel()
      return {}
    elseif what == "way" then
      local host = ask["host"]
      if not (host is string) then return nil, Failure.new("way takes a host") end
      local way, why = self:way(host, ask["agent"] == true, ask["git"] == true)
      if way == nil then return nil, why end
      return { way = way }
    elseif what == "env" then
      return { env = self:env(ask["git"] == true) }
    elseif what == "request" then
      -- What the browser is to send for a program, a key put in where the program holds the word for it.
      local origin, method, path = ask["origin"], ask["method"], ask["path"]
      if not (origin is string) or not (method is string) or not (path is string) then
        return nil, Failure.new("request takes an origin, a method and a path")
      end
      local headers: mut {{string}} = {}
      for _, pair in ipairs(Json.array_of(ask["headers"]) or {}) do
        local both = Json.array_of(pair) or {}
        headers[#headers + 1] = { Json.string_of(both[1]) or "", Json.string_of(both[2]) or "" }
      end
      local got, why = Ways.send({ origin = origin, method = method, path = path, headers = headers, query = Json.string_of(ask["query"]), git = ask["git"] == true, keyed = ask["keyed"] == true, inside = ask["inside"] == true },
        function(name: string): string return self:kept("secret." .. name) end)
      if got == nil then return nil, why end
      local out: mut {Json.Value} = {}
      for _, pair in ipairs(got.headers) do
        out[#out + 1] = Json.array({ pair[1] or "", pair[2] or "" })
      end
      return { headers = Json.array(out), secret = got.secret }
    elseif what == "exit" then
      local name = ask["name"]
      if not (name is string) then return nil, Failure.new("exit takes a name") end
      return self:exit(name)
    elseif what == "machines" then
      return self:machines()
    elseif what == "files" then
      local list, why = self.files:list()
      if list == nil then return nil, why end
      local out: mut {Json.Value} = {}
      for _, f in ipairs(list) do
        local one: mut {string: Json.Value} = { path = f.path, type = f.type, size = f.size, at = f.at, ino = f.ino, agent = f.agent }
        local mode = f.mode
        if mode ~= nil then one["mode"] = mode end
        out[#out + 1] = one
      end
      return { files = Json.array(out) }
    elseif what == "hear" then
      local sound, kind = ask["body"], ask["type"]
      if not (sound is string) or not (kind is string) then
        return nil, Failure.new("hear takes a sound and its type")
      end
      return self:hear(sound, kind)
    elseif what == "sizes" then
      return self:sizes_of(ask)
    elseif what == "lit" then
      return self:lit(ask)
    elseif what == "tap" then
      return self:meant("tap", ask)
    elseif what == "meant" then
      return self:meant("meant", ask)
    elseif what == "rules" then
      -- What open.tl printed, or "" where there is none: the rules of the person's from now on.
      local rules, sizes: mut {Open.Rule}, mut {Open.Size} = {}, {}
      for line in (Json.string_of(ask["text"]) or ""):gmatch("[^\n]+") do
        if line:sub(1, 1) == "{" then
          local said, why = Json.decode_object(line)
          if said == nil then return nil, why end
          for _, row in ipairs(Json.array_of(said["rules"]) or {}) do
            local rule, wrong = Shape.record_of("cosmic.open.Rule"):into(row)
            if rule == nil then return nil, wrong end
            rules[#rules + 1] = rule
          end
          for _, row in ipairs(Json.array_of(said["sizes"]) or {}) do
            local size, wrong = Shape.record_of("cosmic.open.Size"):into(row)
            if size == nil then return nil, wrong end
            sizes[#sizes + 1] = size
          end
        end
      end
      local good, bad = Open.check(rules, sizes)
      if good == nil then return nil, bad end
      self.rules, self.sizes = rules, sizes
      return {}
    elseif what == "components" then
      -- Those that the pages of agents have, and with `html`, a page that is made whole.
      local Components = require("cmd.cosmic.tabos.components")
      local list, why = self.files:list()
      if list == nil then return nil, why end
      local names: mut {string} = {}
      for _, f in ipairs(list) do
        local name = f.path:match("^components/(.+)$")
        if name ~= nil then names[#names + 1] = name end
      end
      local function file(name: string): string?
        local real, _ = self.files:real("components/" .. name)
        local body, _ = self.files:read(real or "")
        return body
      end
      local html = ask["html"]
      if not (html is string) then return { index = Components.index(names, file) } end
      local whole = Components.whole(html, names, file)
      local problems: mut {Json.Value} = {}
      for i, problem in ipairs(whole.problems) do
        problems[i] = problem
      end
      return { html = whole.html, problems = Json.array(problems) }
    elseif what == "read" then
      local path = ask["path"]
      if not (path is string) then return nil, Failure.new("read takes a path") end
      -- With `raw`, a link itself.
      if ask["raw"] ~= true then
        local real, unread = self.files:real(path)
        if real == nil then return nil, unread end
        path = real
      end
      local body, kind, mode, at, ino = self.files:read(path)
      if body == nil then return nil, kind end
      -- The page takes it from there as a Blob (worker.js).
      local file = "/tmp/read." .. tostring(ask["id"])
      local wrote, why = Fs.write(file, body)
      if wrote == nil then return nil, why end
      local got: mut {string: Json.Value} = { file = file, path = path, type = kind, at = at, ino = ino }
      if mode ~= nil then got["mode"] = mode end
      return got
    elseif what == "save" then
      local put, came: mut {Home.Put}, mut {string} = {}, {}
      local _ <close> = Defer.new(function()
        for _, file in ipairs(came) do
          local _, _ = Fs.remove(file)
        end
      end)
      for i, one in ipairs(Json.array_of(ask["put"]) or {}) do
        local change = Json.object_of(one) or {}
        local path, file, mode, at, ino = change["path"], change["file"], change["mode"], change["at"], change["ino"]
        if not (path is string) or not (file is string) then
          return nil, Failure.new("save takes files, each with its path")
        end
        -- A program has followed the links itself, and writes one as a link.
        if ask["raw"] ~= true then
          local real, unread = self.files:real(path)
          if real == nil then return nil, unread end
          path = real
        end
        put[i] = { path = path, mode = if mode is integer then mode else nil end,
          at = if at is integer then at else nil end, ino = if ino is integer then ino else nil end, body = function(): (string) | (nil, Failure)
            return Fs.read(file)
          end }
        came[#came + 1] = file
      end
      local gone: mut {string} = {}
      for i, path in ipairs(Json.array_of(ask["gone"]) or {}) do
        gone[i] = Json.string_of(path) or ""
      end
      local saved, why = self.files:save(put, gone, ask["agent"] == true)
      if saved == nil then return nil, why end
      return self:told(saved)
    elseif what == "measured" then
      -- What the page before this one left behind is none of what this did.
      local took: {Measure.Took} = {}
      if ask["left"] ~= true then
        took, self.took = self.took, {}
      end
      local ok, why = self:measures():take(took, ask["events"], ask["times"])
      if ok == nil then return nil, why end
      return {}
    elseif what == "measure" then
      local sql = ask["sql"]
      local got, why = self:measures():ask(if sql is string then sql else nil end)
      if got == nil then return nil, why end
      local rows: mut {Json.Value} = {}
      for i, row in ipairs(got.rows) do
        rows[i] = row
      end
      return { rows = Json.array(rows), more = got.more }
    elseif what == "undo" then
      local path = ask["path"]
      if not (path is string) then return nil, Failure.new("undo takes a path") end
      local saved, why = self.files:undo(path)
      if saved == nil then return nil, why end
      return self:told(saved)
    end
    return nil, Failure.new("no such request")
  end
end

return function(_argv: {string}): integer
  -- The page says where the store is. Without it this makes none, wherever a person starts it.
  if DATA == "" then
    local _, _ = Stream.to_fd(2):write("cosmic desktop --node runs the node of a desktop in a browser tab, which names its store in TAB_DATA; `cosmic desktop` serves the page\n")
    return 2
  end
  local keys, files = Home.open(DATA)
  -- In a terminal, where no page is, the standard streams are in its place.
  local talk, _ = Pages.open("page:")
  local page: Stream.Writer = talk or Stream.to_fd(1)
  if keys == nil then
    local _, _ = page:write(assert(Json.encode({ event = "broken", why = files.message })) .. "\n")
    return 1
  end
  Poll.run(function()
    local tell: (function(name: string, more: mut {string: Json.Value}))? = nil
    local tunnel = Tunnels.open(keys, function(line: string)
      local say = tell
      if say ~= nil then say("log", { text = line }) end
    end, function()
      local say = tell
      if say ~= nil then say("tunnel", {}) end
    end)
    local desk: Desk = { tunnel = tunnel, page = page, keys = keys, files = files, story = Story.open(keys, files), sites = Sites.open(keys, Env.get("TAB_CA") or ""), streams = {}, turn = Poll.lock("tabos: outside its run"), up = false, login = "", node = nil, site = nil, conns = {}, listeners = {}, dialed = 0,
      agents = {}, asked = {}, questions = 0, pkce = nil, answers = Poll.waiters("tabos: outside its run"), stored = nil, unsaved = "", split = false, unsure = false, measured = nil, took = {}, rules = {}, sizes = {} }
    tell = function(name: string, more: mut {string: Json.Value}) desk:event(name, more) end
    desk:event("ready", {})
    if tunnel:wanted() then
      Poll.spawn(function() tunnel:resume() end)
    end
    local saving = Poll.spawn(function()
      while Clock.sleep(SAVE_EVERY) do
        -- What goes wrong in one is no end of the tab.
        local ok, why = pcall(desk.save, desk)
        if not ok then
          desk:event("log", { text = "The desktop was not saved in the store: " .. tostring(why) })
        end
      end
    end)
    local lines = Stream.lines(talk or Stream.from_fd(0), 2 * MOST)
    for line in lines:each() do
      Poll.spawn(function()
        local ask, bad = Json.decode_object(line)
        if ask == nil then return desk:event("log", { text = bad.message }) end
        local given = ask["id"]
        local id: Json.Value = if given ~= nil then given else 0 end
        local done, why = desk:timed(ask)
        if done == nil then
          desk:send({ id = id, error = why.message })
        else
          desk:send({ id = id, ok = true, value = done })
        end
      end)
    end
    local node = desk.node
    if node ~= nil then node:close() end
    tunnel:stop()
    saving:cancel()
  end)
  return 0
end
