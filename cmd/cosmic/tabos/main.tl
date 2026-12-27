--- A small operating system in a browser tab: a Tailscale node of its own, files and keys in
--- SQLite, connections for the programs of its terminal, and a site on the tailnet. The page draws the windows and asks for the rest
--- over one stream, a JSON object a line: `{id, do, ...}` one way, `{id, ok, ...}` or
--- `{event, ...}` the other. `cosmic desktop --node` runs it ([`cmd/cosmic/main.tl`]).
--- @tree

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local type GithubDevice = require("cosmic.github_device")
local GithubToken = require("cmd.cosmic.tabos.github_token")
local Home = require("cmd.cosmic.tabos.home")
local type HttpClient = require("cosmic.http")
local Json = require("cosmic.json")
local type Oauth = require("cosmic.oauth")
local type McpServer = require("cosmic.mcp.server")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local type Measure = require("cmd.cosmic.tabos.measure")
local Stream = require("cosmic.stream")
local type Commands = require("cmd.cosmic.tabos.commands")
local type verb_spec = require("cmd.cosmic.verb_spec")
local Browsing = require("cmd.cosmic.tabos.browsing")
local Connections = require("cmd.cosmic.tabos.connections")
local Filing = require("cmd.cosmic.tabos.filing")
local Network = require("cmd.cosmic.tabos.network")
local Page = require("cmd.cosmic.tabos.page")
local Saving = require("cmd.cosmic.tabos.saving")
local Texts = require("cmd.cosmic.tabos.texts")
local Ways = require("cmd.cosmic.tabos.ways")
local Open = require("cosmic.open")
local Shape = require("cosmic.shape")

local type Ask = {string: Json.Value}

--- The directory of the store, "" where nothing says.
local DATA <const> = Env.get("TAB_DATA") or ""
local MOST <const> = 24 * 1024 * 1024
--- How many of its own works the program notes until the page asks it to keep them.
local TOOK_MOST <const> = 5000

--- What the program is made of while it runs.
local class Desk
  page: Page.Page
  keys: Home.Keys
  files: Home.Files
  filing: Filing.Filing
  network: Network.Network
  connections: Connections.Connections
  browsing: Browsing.Browsing
  saving: Saving.Saving
  --- The desktop's server of each agent that runs, by the page's number for it.
  agents: mut {integer: McpServer.Instance}
  --- What the page's challenge of a sign-in to OpenRouter was made from, until one signed in.
  mut pkce?: Oauth.Pkce
  --- The sign-in to GitHub, whose token goes with what the person's `git` asks.
  github_token: GithubToken.Kept
  --- What the tab measured, once something is kept of it, and what this did since the last time.
  mut measured?: Measure.Measures
  mut took: mut {Measure.Took}
  --- What the person's open.tl gave.
  mut rules: {Open.Rule}
  mut sizes: {Open.Size}

  --- Has the browser send a request of the tab's own.
  function browse(self, method: string, url: string, how: HttpClient.RequestOptions): (HttpClient.Reply) | (nil, Failure)
    local headers: mut {string: Json.Value} = {}
    for name, value in pairs(how.headers or {}) do
      if value is string then headers[name] = value end
    end
    local got, why = self.page:question("web", { method = method, url = url, headers = headers, body = if how.body is string then how.body else "" end })
    if got == nil then return nil, why end
    return { status = Json.integer_of(got["status"]) or 0, headers = {}, body = Json.string_of(got["body"]) or "" }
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

  --- How the sign-in to GitHub asks: [`desktop.sign_in.relay`] passes it on, as github.com answers no page.
  function github(self): GithubDevice.Options
    return { timeout_ns = Clock.seconds(30), web = "https://" .. Ways.SIGN_IN, request = function(method: string, url: string, how: HttpClient.RequestOptions): (HttpClient.Reply) | (nil, Failure)
      return self:browse(method, url, how)
    end }
  end

  --- Does the words of a command of the terminal that is the tab's own work, which the page knows by the number `talk`, typed in the folder `cwd`.
  function command(self, ask: Ask): Ask
    local number = Json.integer_of(ask["talk"]) or 0
    -- Opened when one is asked for, as the desktop's server is.
    local talk = require("cmd.cosmic.tabos.talk").new(function(what: string, with: Ask): (Ask) | (nil, Failure)
      return self.page:question("talk", { talk = number, what = what, with = with })
    end)
    local typed: mut {string} = {}
    for _, word in ipairs(Json.array_of(ask["words"]) or {}) do
      local text = Json.string_of(word) or ""
      typed[#typed + 1] = text
    end
    local page = Json.string_of(ask["page"]) or ""
    local said = require("cmd.cosmic.tabos.verbs").run(typed, function(read: verb_spec.Read): (string) | (nil, Failure)
      local verb, command = typed[1], read.path[1]
      if verb == "wireguard" then
        local TunnelCommand = require("cmd.cosmic.tabos.tunnel_command")
        local cwd = Json.string_of(ask["cwd"]) or ""
        return TunnelCommand.run(self.network.tunnel, { read = read, origin = Json.string_of(ask["origin"]) or "", talk = talk,
          leaves = function(): (true) | (nil, Failure)
            self.browsing.sites:clear()
            return talk:does("leave")
          end,
          file = function(name: string): (string) | (nil, Failure)
            local real, unread = self.files:real(TunnelCommand.path(name, cwd))
            if real == nil then return nil, unread end
            local body, _ = self.files:read(real)
            if body == nil then return nil, Failure.new("no such file: " .. name) end
            return body
          end })
      elseif verb == "desktop" and command == "store" and read.path[2] ~= "key" then
        return require("cmd.cosmic.tabos.store_command").run(self.saving:store(), { read = read, talk = talk, stamp = Json.string_of(ask["stamp"]) or "", written = Json.string_of(ask["written"]) }, self.saving.unsaved, self.saving.split)
      elseif verb == "desktop" and command == "feedback" then
        return require("cmd.cosmic.tabos.feedback").run(self.saving:store(), { line = read.line, talk = talk, written = Json.string_of(ask["written"]),
          about = "cosmic " .. (require("cmd.cosmic.version").build_name() or "of no release") .. (if page ~= "" then ", page " .. page else "" end) .. ", " .. (Json.string_of(ask["browser"]) or "") })
      elseif verb ~= "desktop" or command == "store" or command == "status" or command == "update" then
        return require("cmd.cosmic.tabos.commands").run(self:state((Json.string_of(ask["origin"]) or "") .. "/"), { read = read, page = page, by_hand = ask["by_hand"] == true, talk = talk })
      end
      return require("cmd.cosmic.tabos.keeping").run({ read = read, by_hand = ask["by_hand"] == true, talk = talk })
    end)
    return { text = said.out, err = said.err, why = said.why, status = said.status }
  end

  --- What `cosmic desktop status` and its like have of this tab, whose page is at `site`.
  function state(self, site: string): Commands.Desk
    return { read = function(name: string): string
      return self.keys:kept(name)
    end,
      write = function(name: string, value: string): (true) | (nil, Failure)
        return self.keys:write(name, value)
      end,
      status = function(): (Ask) | (nil, Failure) return self.network:status() end,
      serve = function(on: boolean): (true) | (nil, Failure)
        local ok, why = self.network:serve(on)
        if ok == nil then return nil, why end
        self.page:event("up", {})
        return true
      end,
      joining = function(): string?
        return if self.network.node ~= nil then self.network.login else nil end
      end,
      tunnel = function(): string?
        local s = self.network.tunnel:status()
        if not s.kept then return nil end
        return if not s.wanted then "down" elseif s.up then "up" else "not up" .. (if s.why ~= "" then ": " .. s.why else " yet" end) end
      end,
      trouble = function(): string
        return if self.saving.split then "another device saved since" else self.saving.unsaved end
      end,
      id = function(): (string) | (nil, Failure)
        return require("cmd.cosmic.tabos.carry").id(self.keys)
      end,
      build = function(): string? return require("cmd.cosmic.version").build_name() end,
      page = function(): (HttpClient.Reply) | (nil, Failure)
        local got, why = self.page:question("web", { method = "GET", url = site, cache = "no-cache" })
        if got == nil then return nil, why end
        return { status = Json.integer_of(got["status"]) or 0, headers = {}, body = Json.string_of(got["body"]) or "" }
      end,
      tunneled = function(): boolean return self.network.tunnel:carries_all() end,
      sign_in = function(): (string) | (nil, Failure) return self:sign_in() end,
      signed_in = function(pasted: string): (string) | (nil, Failure)
        local OpenRouterSignIn = require("cosmic.agent.openrouter_sign_in")
        local pkce = self.pkce
        if pkce == nil and pasted:sub(1, 3) ~= "sk-" then
          return nil, Failure.new("another terminal signed in meanwhile: ask for a new code with `cosmic agent key openrouter`")
        end
        local got, why = OpenRouterSignIn.key(pasted, if pkce ~= nil then pkce.verifier else "" end, { timeout_ns = Clock.seconds(30),
          request = function(method: string, url: string, how: HttpClient.RequestOptions): (HttpClient.Reply) | (nil, Failure)
            return self:browse(method, url, how)
          end })
        if got == nil then return nil, why end
        self.pkce = nil
        return got
      end,
      github = function(): GithubDevice.Options return self:github() end }
  end

  --- The variables that a program is started with: the words that stand for the keys kept here.
  function env(self, git: boolean): Ask
    local out: mut {string: Json.Value} = {}
    for _, one in ipairs(Ways.COMPANIES) do
      if self.keys:kept("secret." .. one.id) ~= "" then out[one.env] = one.stands end
    end
    if git and self.keys:kept("secret.github") ~= "" then
      out["GITHUB_TOKEN"] = Ways.GITHUB
    end
    return out
  end

  --- Has the page do `what` for the agent `agent`: its answer. The page asks the person where it must, answers each
  --- question, and gives up those of an agent that ended.
  function ask_page(self, agent: integer, what: string, with: Ask): (Ask) | (nil, Failure)
    return self.page:question("desk", { agent = agent, what = what, with = with })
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

  --- Does what `ask` asks: the part of the tab that knows such a request, or this.
  function act(self, ask: Ask): (Ask) | (nil, Failure)
    local what = Json.string_of(ask["do"]) or ""
    if Texts.DOES[what] ~= nil then return Texts.DOES[what]!(self.files, ask) end
    if Filing.DOES[what] ~= nil then return Filing.DOES[what]!(self.filing, ask) end
    if Connections.DOES[what] ~= nil then return Connections.DOES[what]!(self.connections, ask) end
    if Browsing.DOES[what] ~= nil then return Browsing.DOES[what]!(self.browsing, ask) end
    if Saving.DOES[what] ~= nil then return Saving.DOES[what]!(self.saving, ask) end
    if Network.DOES[what] ~= nil then return Network.DOES[what]!(self.network, ask) end
    if what == "answer" then
      return self.page:answered(ask)
    elseif what == "leave" then
      self.browsing.sites:clear()
      local left, why = self.network:leave()
      self.browsing:anew()
      if left == nil then return nil, why end
      return left
    elseif what == "hello" then
      -- The companies whose models this tab holds a key for.
      local models: mut {Json.Value} = {}
      for _, one in ipairs(Ways.COMPANIES) do
        if self.keys:kept("secret." .. one.id) ~= "" then models[#models + 1] = one.id end
      end
      return { control = self.keys:kept("tab.control"), name = self.keys:kept("tab.name"), control_key = self.keys:kept("tab.key"), up = self.network.up, down = self.keys:kept("tab.down") ~= "",
        models = Json.array(models), tunnel = { wanted = self.network.tunnel:wanted(), up = self.network.tunnel.tunnel ~= nil, all = self.network.tunnel:carries_all() } }
    elseif what == "desktop" then
      local agent, line = ask["agent"], ask["line"]
      if not (agent is integer) then return nil, Failure.new("desktop takes an agent") end
      return self:desktop(agent, if line is string then line else nil end)
    elseif what == "secret" then
      -- Of the page's own code alone: no program of the terminal can ask.
      local name, value = ask["name"], ask["value"]
      if not (name is string) then return nil, Failure.new("secret takes a name") end
      if value is string then
        local ok, why = self.keys:write("secret." .. name, value)
        if ok == nil then return nil, why end
        return {}
      end
      return { value = self.keys:kept("secret." .. name) }
    elseif what == "command" then
      return self:command(ask)
    elseif what == "wireguard cancel" then
      self.network.tunnel:cancel()
      return {}
    elseif what == "env" then
      return { env = self:env(ask["git"] == true) }
    elseif what == "request" then
      -- What the browser is to send for a program, a key put in where the program holds the word for it.
      local origin, method, path = ask["origin"], ask["method"], ask["path"]
      if not (origin is string) or not (method is string) or not (path is string) then
        return nil, Failure.new("request takes an origin, a method and a path")
      end
      local token = ""
      local headers: mut {{string}} = {}
      for _, pair in ipairs(Json.array_of(ask["headers"]) or {}) do
        local both = Json.array_of(pair) or {}
        headers[#headers + 1] = { Json.string_of(both[1]) or "", Json.string_of(both[2]) or "" }
        if ask["git"] == true and Json.string_of(both[2]) == "Bearer " .. Ways.GITHUB then
          local got, why = self.github_token:now(self:github())
          if got == nil then return nil, why end
          token = got
        end
      end
      local got, why = Ways.send({ origin = origin, method = method, path = path, headers = headers, query = Json.string_of(ask["query"]), git = ask["git"] == true, keyed = ask["keyed"] == true, inside = ask["inside"] == true },
        function(name: string): string
          return if name == "github" then token else self.keys:kept("secret." .. name) end
        end)
      if got == nil then return nil, why end
      local out: mut {Json.Value} = {}
      for _, pair in ipairs(got.headers) do
        out[#out + 1] = Json.array({ pair[1] or "", pair[2] or "" })
      end
      return { headers = Json.array(out), secret = got.secret }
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
  local out: Stream.Writer = talk or Stream.to_fd(1)
  if keys == nil then
    local _, _ = out:write(assert(Json.encode({ event = "broken", why = files.message })) .. "\n")
    return 1
  end
  Poll.run(function()
    local page, ca = Page.new(out), Env.get("TAB_CA") or ""
    local network = Network.new(page, keys, files)
    local desk: Desk = { page = page, keys = keys, files = files, filing = Filing.new(page, files), network = network, connections = Connections.new(page, network, ca),
      browsing = Browsing.new(page, network, keys, ca), saving = Saving.new(page, DATA, keys, files), agents = {}, pkce = nil, github_token = GithubToken.new(keys), measured = nil, took = {}, rules = {}, sizes = {} }
    page:event("ready", {})
    if network.tunnel:wanted() then
      Poll.spawn(function() network.tunnel:resume() end)
    end
    local saves = Poll.spawn(function() desk.saving:goes_on() end)
    local lines = Stream.lines(talk or Stream.from_fd(0), 2 * MOST)
    for line in lines:each() do
      Poll.spawn(function()
        local ask, bad = Json.decode_object(line)
        if ask == nil then return page:event("log", { text = bad.message }) end
        local given = ask["id"]
        local id: Json.Value = if given ~= nil then given else 0 end
        local done, why = desk:timed(ask)
        if done == nil then
          page:send({ id = id, error = why.message })
        else
          page:send({ id = id, ok = true, value = done })
        end
      end)
    end
    local node = network.node
    if node ~= nil then node:close() end
    network.tunnel:stop()
    saves:cancel()
  end)
  return 0
end
