--- `cosmic machine --page`: gives the page of use.cosmic.as at http://localhost:PORT, and carries the Unix sockets of
--- this computer to it as WebSockets. One more socket, `computer`, is a machine of this process itself.
--- doc/guides/page.md describes the protocol.

local Clock = require("cosmic.clock")
local Cookies = require("cosmic.web.cookies")
local Defer = require("cosmic.defer")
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
local Stream = require("cosmic.stream")
local WebSocket = require("cosmic.http.websocket")

--- The name of the socket that is a machine of this process.
local COMPUTER <const> = "computer"
--- The most bytes in one message of the page.
local MOST <const> = 1 << 26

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

--- Carries the bytes between `page` and the Unix socket `path` until both directions end, or one fails.
local function carry(page: Bytes, path: string)
  local there, _ = Net.connect(Net.unix(path))
  -- The page learns it by the end of the WebSocket.
  if there == nil then return end
  local _ <close> = Defer.new(function() local _, _ = there:close() end)
  Poll.within(function()
    local function one(from: Stream.Reader, to: Stream.Writer, ends: function(): (true) | (nil, Failure))
      if Stream.copy(from, to) ~= nil and ends() ~= nil then return end
      -- The other direction waits for bytes that nobody needs now.
      local _, _ = there:close()
      local _, _ = page:close()
    end
    local on = Poll.spawn(function()
      one(page, there, function(): (true) | (nil, Failure) return there:shutdown("write") end)
    end)
    local back = Poll.spawn(function()
      one(there, page, function(): (true) | (nil, Failure) return page.socket:send("", "binary") end)
    end)
    local _, _ = on:join()
    local _, _ = back:join()
  end)
end

--- The page at one port.
local class Page
  port: integer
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
  --- The paths of the Unix sockets, by name.
  sockets: {string: string}
  sessions: mut {string: boolean}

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
    return self.sessions[Cookies.parse(request.headers["cookie"])[self.cookie] or ""] == true
  end

  --- Opens the socket `name` for `request`.
  function open(self, name: string, request: Server.Request): Server.Reply
    local path = self.sockets[name]
    if path == nil and name ~= COMPUTER then
      return reply(404, "there is no socket " .. name)
    end
    -- Refuses a page of another origin, which the browser gives the cookie too.
    return WebSocket.accept(request, function(socket: WebSocket.Socket)
      local bytes: Bytes = { socket = socket, ended = false, skip = nil }
      if path ~= nil then return carry(bytes, path) end
      -- If the connection fails, its programs have ended, and there is no client to tell.
      if Machine.serve(bytes, bytes) ~= nil then local _, _ = socket:send("", "binary") end
    end, { max_message_bytes = MOST })
  end

  --- Answers one request.
  function handle(self, request: Server.Request): Server.Reply
    local method, path = request.method, request.path
    if request.headers["host"] ~= "localhost:" .. tostring(self.port) then
      return { status = 302, headers = { ["Location"] = self.origin .. "/" } }
    end
    if method == "POST" and path == "/sign-in" then
      local body, unread = Stream.read_all(request.body)
      if body == nil then return reply(400, tostring(unread)) end
      local given = Json.decode_object(body)
      if given == nil then return reply(400, "the body is not a JSON object") end
      return self:sign_in(Json.string_of(given["key"]) or "", Json.string_of(given["code"]) or "")
    end
    if method ~= "GET" then return reply(404) end
    local name = path:match("^/sockets/([^/]+)$")
    if path ~= "/sockets" and name == nil then return self:give(request.target) end
    if not self:known(request) then
      return reply(401, "Sign in at " .. self.origin .. "/sign-in")
    end
    if name ~= nil then return self:open(name, request) end
    local names: mut {string} = { COMPUTER }
    for one in pairs(self.sockets) do
      if one ~= COMPUTER then names[#names + 1] = one end
    end
    table.sort(names)
    return { status = 200, body = assert(Json.encode({ sockets = Json.array(names) })), headers = { ["Content-Type"] = "application/json" } }
  end
end

local record machine_page
end

--- Returns the file with the keys that can sign in, or nil if `env` has no home folder.
function machine_page.keys(env: function(string): string?): string?
  local base = env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) == "/" then return base .. "/cosmic/page-keys" end
  local home = env("HOME") or ""
  return if home:sub(1, 1) == "/" then home .. "/.config/cosmic/page-keys" else nil end
end

--- Serves the page of `site` and the sockets of this process at `port` until a signal arrives. `keys` is the file with
--- the keys that can sign in. Prints where to sign in once it listens. Returns nil and a Failure if it cannot listen.
function machine_page.serve(port: integer, site: string, keys: string): (true) | (nil, Failure)
  local origin <const> = "http://localhost:" .. tostring(port)
  local page: Page = {
    port = port, site = (site:gsub("/+$", "")), origin = origin, cookie = "page-" .. tostring(port), key = keys,
    code = assert(Oauth.random(16)), sockets = Machine.sockets(), sessions = {},
  }
  local served, why = Server.serve({
    listeners = { Net.tcp("127.0.0.1", port) },
    -- For a client that does not read what its programs write.
    grace_ns = Clock.seconds(5),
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
