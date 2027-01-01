--- `cosmic machine --page`: gives the page of use.cosmic.as at http://localhost:PORT, and carries the Unix sockets of
--- this computer to it as WebSockets. One more socket, `computer`, is a machine of this process itself.
--- doc/guides/host.md describes the protocol. The page also gets the services that `--service` names, in 9P2000.L.

local Clock = require("cosmic.clock")
local Cookies = require("cosmic.web.cookies")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local type Factotum = require("cosmic.service.factotum")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local type Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local Url = require("cosmic.url")
local WebSocket = require("cosmic.http.websocket")
local ninep_user = require("internal.cosmic.ninep_user")

--- The name of the socket that is a machine of this process.
local COMPUTER <const> = "computer"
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

local interface Both is Stream.Reader, Stream.Writer
end

--- The bytes of a WebSocket. An empty message ends those of one direction, as a WebSocket has no such end itself.
local class Bytes is Both
  socket: WebSocket.Socket
  mut ended: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if self.ended then return false end
    local got, why = self.socket:receive()
    if got == nil then return nil, why end
    if got.kind == "close" then
      return nil, Failure.new("the page closed the socket")
    end
    self.ended = got.data == ""
    if self.ended then return false end
    return got.data
  end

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

--- Carries the bytes between `page` and the Unix socket `path` until both directions have ended, or the page is gone. What
--- the page says goes through `named`, if that is given. This is then 9P, where no direction ends alone.
local function carry(page: Bytes, path: string, named?: ninep_user.Named)
  local there, _ = Net.connect(Net.unix(path))
  -- The page learns it by the end of the WebSocket.
  if there == nil then return end
  local _ <close> = Defer.new(function() local _, _ = there:close() end)
  local socket = page.socket
  -- What the page said and the other end has not taken. The page is heard meanwhile, as only that shows that it is gone.
  local waiting: mut {string} = {}
  local size = 0
  -- How many bytes the other end took.
  local written = 0
  -- Whether the page has ended its bytes, whether the other end has them all or takes no more, and whether it has ended
  -- its own.
  local said, taken, given = false, false, false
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
          local _, _ = there:shutdown("write")
          break
        elseif news:wait() == nil then
          return
        end
      end
      taken = true
      news:notify_all()
      if given then local _, _ = socket:close() end
    end)
    local reading = Poll.spawn(function()
      local all = Stream.copy(there, page) ~= nil and named == nil and socket:send("", "binary") ~= nil
      given = true
      if taken or not all then local _, _ = socket:close() end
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
        -- The other end still gets what the page said before, unless it stops to take it.
        said = true
        news:notify_all()
        local before = -1
        while before ~= written and writing:join(LAST) == nil do before = written end
        break
      end
      said = said or (named == nil and got.data == "")
      if not said and not taken then
        local bytes = if named ~= nil then named:take(got.data) else got.data end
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
  --- Returns the keys of the person for the programs of the computer.
  own: function(): Factotum.Keys?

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

  --- Opens the socket `name` for `request`.
  function open(self, name: string, request: Server.Request): Server.Reply
    local path = Machine.sockets()[name]
    if path == nil and name ~= COMPUTER then
      return reply(404, "there is no socket " .. name)
    end
    -- Refuses a page of another origin, which the browser gives the cookie too.
    return WebSocket.accept(request, function(socket: WebSocket.Socket)
      local bytes: Bytes = { socket = socket, ended = false, skip = nil }
      if path ~= nil then return carry(bytes, path) end
      -- If the connection fails, its programs have ended, and there is no client to tell.
      if Machine.serve(bytes, bytes, self.own()) ~= nil then
        local _, _ = socket:send("", "binary")
      end
    end, { max_message_bytes = MOST, timeout_ns = PATIENCE })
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
        local bytes: Bytes = { socket = socket, ended = false, skip = nil }
        carry(bytes, path, ninep_user.named(user))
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
    local kind, name = path:match("^/(%a+)/([^/]+)$")
    if kind == nil then kind = path:match("^/(%a+)$") end
    if kind ~= "sockets" and kind ~= "services" then return self:give(request.target) end
    if not self:known(request) then
      return reply(401, "Sign in at " .. self.origin .. "/sign-in")
    end
    if name ~= nil then
      local plain, why = Url.unescape(name)
      if plain == nil then return reply(400, tostring(why)) end
      return if kind == "services" then self:connect(plain, request) else self:open(plain, request) end
    end
    local names: mut {string} = {}
    if kind == "services" then
      for one in pairs(self.services) do
        names[#names + 1] = one
      end
    else
      names[1] = COMPUTER
      for one in pairs(Machine.sockets()) do
        if one ~= COMPUTER then names[#names + 1] = one end
      end
    end
    table.sort(names)
    return { status = 200, body = assert(Json.encode({ [kind] = Json.array(names) })), headers = { ["Content-Type"] = "application/json" } }
  end
end

local record machine_page
  type Given = Given
  --- What the server calls as it starts and ends ([`Server.ServeSpec`]).
  record Hooks
    on_start: function(): true
    on_end: function()
    --- Returns the keys of the person that the programs of the computer can use, as [`Machine.serve`] takes them.
    own: function(): Factotum.Keys?
  end
end

--- Returns the file with the keys that can sign in, or nil if `env` has no home folder.
function machine_page.keys(env: function(string): string?): string?
  local base = env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) == "/" then return base .. "/cosmic/page-keys" end
  local home = env("HOME") or ""
  return if home:sub(1, 1) == "/" then home .. "/.config/cosmic/page-keys" else nil end
end

--- Serves the page of `site` and the sockets of this process at `port` until a signal arrives. `keys` is the file with
--- the keys that can sign in. `services` are the services for the page by name. `hooks` are called as the server starts and ends, and for each connection to the computer. Prints where to sign in once it listens. Returns nil and a Failure if it cannot listen.
function machine_page.serve(port: integer, site: string, keys: string, services: {string: machine_page.Given}, hooks: machine_page.Hooks): (true) | (nil, Failure)
  -- A browser leaves out port 80.
  local origin <const> = "http://localhost" .. (if port == 80 then "" else ":" .. tostring(port) end)
  local page: Page = {
    site = (site:gsub("/+$", "")), origin = origin, cookie = "page-" .. tostring(port), key = keys,
    code = assert(Oauth.random(16)), sessions = {}, services = services, own = hooks.own,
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
