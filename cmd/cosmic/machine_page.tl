--- `cosmic machine --page`: gives the page of use.cosmic.as at http://localhost:PORT, and the services that `--service`
--- names to its programs. An app, such as the one of cosmic-lua/use for macOS, asks as the page does:
---
--- - `POST /sign-in` with `{"key": ..., "code": ...}` gives a cookie, or the status 403. The other requests here need it.
--- - `GET /services` gives the names of the services, as `{"services": ["notes"]}`.
--- - `GET /services/NAME` is a WebSocket with the bytes of 9P2000.L in its binary messages, cut anywhere.
---
--- Any other GET is for a file of the page, with the status and the headers that its site gives.

local configuration = require("internal.cosmic.configuration")
local Clock = require("cosmic.clock")
local Cookies = require("cosmic.web.cookies")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local type Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local Url = require("cosmic.url")
local WebSocket = require("cosmic.http.websocket")
local ninep_user = require("internal.cosmic.ninep_user")

--- The most bytes in one message of the page, and the most that wait for a socket.
local MOST <const> = 1 << 26
--- How many bytes are written at once.
local PIECE <const> = 1 << 16
--- How long the other end may take no byte once the page is gone.
local LAST <const> = Clock.seconds(5)
--- How long a page may stop to read, as one does that a debugger holds.
local PATIENCE <const> = Clock.hours(1)

local function reply(status: integer, body?: string): Server.Reply
  return { status = status, body = body, headers = { ["Content-Type"] = "text/plain; charset=utf-8" } }
end

--- What a service says, as messages of a WebSocket.
local class Said is Stream.Writer
  socket: WebSocket.Socket

  function write(self, bytes: string): (true) | (nil, Failure)
    if bytes == "" then return true end
    return self.socket:send(bytes, "binary")
  end

  function close(self): (true) | (nil, Failure)
    return self.socket:close()
  end

  function abort(self): (true) | (nil, Failure)
    return self.socket:close()
  end
end

--- Carries the bytes of 9P between `socket` and the service at the Unix socket `path` until either is gone. What the page says goes
--- through `named`.
local function carry(socket: WebSocket.Socket, path: string, named: ninep_user.Named)
  local there, _ = Net.connect(Net.unix(path))
  -- The page learns it by the end of the WebSocket.
  if there == nil then return end
  local _ <close> = Defer.new(function() local _, _ = there:close() end)
  -- What the page said and the service has not taken. The page is heard meanwhile, as only that shows that it is gone.
  local waiting: mut {string} = {}
  local size = 0
  -- How many bytes the service took.
  local written = 0
  -- Whether the page is gone, and whether the service has all its bytes or takes no more.
  local said, taken = false, false
  Poll.within(function()
    local news = Poll.notifier()
    local writing = Poll.spawn(function()
      while true do
        local bytes = table.concat(waiting)
        waiting, size = {}, 0
        news:notify_all()
        if bytes ~= "" then
          local failed = false
          for at = 1, #bytes, PIECE do
            local piece = bytes:sub(at, at + PIECE - 1)
            failed = there:write(piece) == nil
            if failed then break end
            written = written + #piece
          end
          if failed then break end
        elseif said then
          break
        elseif news:wait() == nil then
          return
        end
      end
      taken = true
      news:notify_all()
    end)
    local reading = Poll.spawn(function()
      local out: Said = { socket = socket }
      local _, _ = Stream.copy(there, out)
      local _, _ = socket:close()
    end)
    -- Also where the server stops, which closes this task.
    local _ <close> = Defer.new(function()
      writing:cancel()
      reading:cancel()
    end)
    while true do
      local got, _ = socket:receive()
      if got == nil then break end
      if got.kind == "close" then
        -- The service still gets what the page said before, unless it stops to take it.
        said = true
        news:notify_all()
        local before = -1
        while before ~= written and writing:join(LAST) == nil do before = written end
        break
      end
      if not taken then
        local bytes = named:take(got.data)
        if bytes == nil then break end
        waiting[#waiting + 1] = bytes
        size = size + #bytes
      end
      news:notify_all()
      while size > MOST and not taken do
        if news:wait(PATIENCE) == nil then return end
      end
    end
  end)
end

--- A service for the page: one of the two.
local record Given
  --- The path of its socket.
  socket?: string
  --- Its files, if this process has them.
  files?: Service.At
end

--- The page at one port.
local class Page
  --- The address that has the files of the page.
  site: string
  --- The address of this page.
  origin: string
  --- The name of the cookie of a session.
  cookie: string
  --- The file with the hashes of the keys that can sign in, one on each line.
  key: string
  --- The code with which a new key can sign in. After that, the key needs no code.
  code: string
  sessions: mut {string: boolean}
  --- The services that the page can have, by name.
  services: {string: Given}

  --- Signs a page or an app in with `key`, which comes from a passkey or from the app. The first time, a key needs
  --- `code`.
  function sign_in(self, key: string, code: string): Server.Reply
    local hash = Hash.hex_sha256(key)
    local kept, _ = Fs.read(self.key)
    local known = false
    for one in (kept or ""):gmatch("%x+") do
      known = Hash.equal(one, hash) or known
    end
    if not known then
      if not Hash.equal(code, self.code) then return reply(403) end
      assert(Fs.mkdirs(Fs.dirname(self.key)))
      assert(Fs.save(self.key, if kept ~= nil then kept .. "\n" .. hash else hash end))
    end
    local session = assert(Oauth.random(32))
    self.sessions[session] = true
    return { status = 204, headers = { ["Set-Cookie"] = assert(Cookies.format(self.cookie, session, { same_site = "Strict" })) } }
  end

  --- Returns the file of the site at `target`.
  function give(self, target: string): Server.Reply
    local got, why = Http.request("GET", self.site .. target, { timeout_ns = Clock.seconds(60), follow = false, max_bytes = 1 << 28 })
    if got == nil then return reply(502, self.site .. " did not answer: " .. tostring(why)) end
    local headers: mut {string: string | {string}} = {}
    for name, value in pairs(got.headers) do
      if not (name == "connection" or name == "content-length" or name == "date" or name == "server" or name == "transfer-encoding") then
        headers[name] = value
      end
    end
    return { status = got.status, body = got.body, headers = headers }
  end

  --- Returns whether the page or an app that is signed in sent `request`.
  function known(self, request: Server.Request): boolean
    return self.sessions[self:session(request)] == true
  end

  --- Returns the session that `request` names, "" if it names none.
  function session(self, request: Server.Request): string
    return Cookies.parse(request.headers["cookie"])[self.cookie] or ""
  end

  --- Opens the service `name` for `request`. The service gets the name of its caller from here: `page-` and a number of the
  --- session.
  function connect(self, name: string, request: Server.Request): Server.Reply
    local service = self.services[name]
    if service == nil then return reply(404, "there is no service " .. name) end
    local user = "page-" .. Hash.hex_sha256(self:session(request)):sub(1, 8)
    -- Both refuse a page of another origin, which the browser gives the cookie too.
    local path, files = service.socket, service.files
    if path ~= nil then
      return WebSocket.accept(request, function(socket: WebSocket.Socket)
        carry(socket, path, ninep_user.named(user))
      end, { max_message_bytes = MOST, timeout_ns = PATIENCE })
    end
    -- All connections have the same, because one program can open `clone` and another the files of that id.
    return Directory.accept(request, function(inner: string, _: string): Directory.File?
      return assert(files)(inner, user)
    end)
  end

  --- Answers one request.
  function handle(self, request: Server.Request): Server.Reply
    local method, path = request.method, request.path
    if "http://" .. (request.headers["host"] or "") ~= self.origin then
      return { status = 302, headers = { ["Location"] = self.origin .. "/" } }
    end
    if method == "POST" and path == "/sign-in" then
      local body, unread = Stream.read_all(request.body)
      if body == nil then return reply(400, tostring(unread)) end
      local given = Json.decode_object(body)
      if given == nil then return reply(400, "the body is not a JSON object") end
      local key = Json.string_of(given["key"]) or ""
      if key == "" then return reply(400, "the body has no key") end
      return self:sign_in(key, Json.string_of(given["code"]) or "")
    end
    if method ~= "GET" then return reply(404) end
    local name = path:match("^/services/([^/]+)$")
    if name == nil and path ~= "/services" then return self:give(request.target) end
    if not self:known(request) then
      return reply(401, "Sign in at " .. self.origin .. "/sign-in")
    end
    if name ~= nil then
      local plain, why = Url.unescape(name)
      if plain == nil then return reply(400, tostring(why)) end
      return self:connect(plain, request)
    end
    local names: mut {string} = {}
    for one in pairs(self.services) do
      names[#names + 1] = one
    end
    table.sort(names)
    return { status = 200, body = assert(Json.encode({ services = Json.array(names) })), headers = { ["Content-Type"] = "application/json" } }
  end
end

local record machine_page
  type Given = Given
  --- What the server calls as it starts and ends ([`Server.ServeSpec`]).
  record Hooks
    on_start: function(): (true) | (nil, Failure)
    on_end: function()
  end
end

--- Returns the file with the keys that can sign in, or nil if `env` has no home folder.
function machine_page.keys(env: function(string): string?): string?
  return configuration.path(env, "page-keys")
end

--- Serves the page of `site` at `port` until a signal arrives. `keys` is the file with
--- the keys that can sign in. `services` are the services for the page by name. `hooks` are called as the server starts
--- and ends. Prints where to sign in once it listens. Returns nil and a Failure if it cannot listen.
function machine_page.serve(port: integer, site: string, keys: string, services: {string: machine_page.Given}, hooks: machine_page.Hooks): (true) | (nil, Failure)
  -- A browser leaves out port 80.
  local origin <const> = "http://localhost" .. (if port == 80 then "" else ":" .. tostring(port) end)
  local page: Page = {
    site = (site:gsub("/+$", "")), origin = origin, cookie = "page-" .. tostring(port), key = keys,
    code = assert(Oauth.random(16)), sessions = {}, services = services,
  }
  local served, why = Server.serve({
    listeners = { Net.tcp("127.0.0.1", port) },
    -- For a client that does not read what its programs write.
    grace_ns = Clock.seconds(5),
    on_start = hooks.on_start,
    on_end = hooks.on_end,
    on_ready = function(_: {Net.Address}, _: Net.Server)
      local sign_in <const> = origin .. "/sign-in"
      local _, _ = Fs.stdout:write(sign_in .. (if Fs.stat(keys) == nil then "#" .. page.code else "" end) ..
          "\nFor a new app: " .. page.code .. "\nFor a new passkey: " .. sign_in .. "#" .. page.code .. "\n")
    end,
    handle = function(request: Server.Request): Server.Reply return page:handle(request) end,
  })
  if served == nil then return nil, why end
  return true
end

return machine_page
