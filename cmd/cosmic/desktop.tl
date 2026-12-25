--- `cosmic desktop`: serves the desktop that runs in a browser tab, the page of cmd/cosmic/static/desktop, with the two
--- programs that it runs: this cosmic, and the tab's own node, cmd/cosmic/tabos. The help page ([`cmd.cosmic.help.desktop`]) says
--- what it does.
---
--- A program is the bare core for wasm, one for both, and a database, which the page asks for in parts (`PartedBytes` of
--- core/wasm/host.mjs). The database of the first is the one this cosmic carries, and the other is made from its modules
--- when it is asked for first. core/wasm/parts.mjs lays the parts out for a slow network, with what a start reads in the
--- first ones; here each lies where it is.

local Array = require("cosmic.array")
local Defer = require("cosmic.defer")
local Embed = require("internal.build.embed")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local ProxyLine = require("cmd.cosmic.proxy_line")
local Server = require("cosmic.http.server")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local bare = require("internal.build.bare")
local type Net = require("cosmic.net")
local type verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
end

--- The pages of a part, and the bytes of a page.
local PER <const>, PAGE <const> = 64, 4096
--- The main module of the tab's own node.
local NODE <const> = "cmd.cosmic.tabos.main"
--- What the core that a page runs is named by.
local WASM <const> = "wasi-wasm32"

--- The address of this machine that a page is at by name: a browser gives a passkey to a page with a name alone, and keeps
--- the files of the two apart.
local LOOPBACK <const> = "^127%.0%.0%.1(:?%d*)$"

--- Where a person finds the page served at `shown`.
local function named(shown: string): string
  return (shown:gsub(LOOPBACK, "localhost%1"))
end

--- What is served at a path.
local record File
  type: string
  data: string
  gzip?: string
end

--- The row of the file of the page at `path`, or none.
local function rows_of(path: string): ({Sqlite.Row}) | (nil, Failure)
  local databases = Store.databases()
  -- The binary's own database is always the last of them.
  return Array.at(databases, #databases):rows(
    "SELECT type, data, gzip FROM payload WHERE program = 'cosmic' AND path = ?1", { { text = "desktop/" .. path } })
end

--- The file of the page at `path`, which this cosmic carries, or nil and why not.
local function carried(path: string): (File) | (nil, Failure)
  local rows, why = rows_of(path)
  if rows == nil then return nil, why end
  local row = rows[1]
  if row == nil then return nil, Failure.new(path .. ": the page has no such file") end
  return { type = row:text(1), data = row:bytes(2), gzip = if row:null(3) then nil else row:blob(3) end }
end

--- The bytes of the database that `make` puts at the path it is given.
local function made_by(make: function(path: string): (true) | (nil, Failure)): (string) | (nil, Failure)
  local folder, unmade = Fs.mkdtemp("cosmic-desktop-")
  if folder == nil then return nil, unmade end
  local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(folder) end)
  local path = folder .. "/made.db"
  local made, why = make(path)
  if made == nil then return nil, why end
  return Fs.read(path)
end

--- The database of the tab's node, made of the modules this cosmic carries.
local function node(): (string) | (nil, Failure)
  return made_by(function(path: string): (true) | (nil, Failure)
    local sealed, why = Store.seal(Store.closure({ NODE }), path, { main = NODE })
    if sealed == nil then return nil, why end
    return true
  end)
end

--- This cosmic's own database, which programs in the tab can read: without the desktop that it may carry.
local function own(): (string) | (nil, Failure)
  local whole, why = Store.own_database()
  if whole == nil then return nil, why end
  local state, unread = rows_of("state.sealed")
  if state == nil then return nil, unread end
  if #state == 0 then return whole end
  return made_by(function(path: string): (true) | (nil, Failure)
    local wrote, why2 = Fs.write(path, whole)
    if wrote == nil then return nil, why2 end
    local db_opened, why3 = Sqlite.open(path, { writable = true, create = false })
    if db_opened == nil then return nil, why3 end
    local db <close> = db_opened
    return db:exec("DELETE FROM payload WHERE program = 'cosmic' AND path = 'desktop/state.sealed'; VACUUM")
  end)
end

--- The page. It names the desktop that this cosmic carries, if one was put in it (cmd/cosmic/tabos/carry.tl).
local function page(): (File) | (nil, Failure)
  local index, why = carried("index.html")
  if index == nil then return nil, why end
  local state = carried("state.sealed")
  if state == nil then return index end
  local data = index.data:gsub("<html ", '<html data-carries="' .. Hash.hex_sha256(state.data):sub(1, 16) .. '" ', 1)
  return { type = index.type, data = data }
end

--- What gives each file, from the core `core`: a database is made once.
local function files(core: string): function(path: string): (File) | (nil, Failure)
  local made: mut {string: string} = {}
  local makers: {string: function(): (string) | (nil, Failure)} = { cosmic = own, tabos = node }
  return function(path: string): (File) | (nil, Failure)
    if path == "core.wasm" then return { type = "application/wasm", data = core } end
    if path == "launcher.bin" then
      local head, why = Embed.portable.prefix()
      if head == nil then return nil, Failure.new(why) end
      return { type = "application/octet-stream", data = head }
    end
    if path == "index.html" then return page() end
    local program, name = path:match("^(%l+)/([%w.]+)$")
    local maker = if program ~= nil then makers[program] else nil end
    if program == nil or name == nil or maker == nil then return carried(path) end
    local database = made[program]
    if database == nil then
      local bytes, why = maker()
      if bytes == nil then return nil, why end
      database = bytes
      made[program] = bytes
    end
    if name == "index.json" then
      local text, why = Json.encode({ size = #database, page = PAGE, per = PER, start = 0, first = Json.array({}) })
      if text == nil then return nil, why end
      return { type = "application/json", data = text }
    end
    local number = math.tointeger(tonumber(name:match("^(%d%d?%d?%d?%d?)%.wasm$")))
    if number == nil or number * PER * PAGE >= #database then
      return nil, Failure.new(path .. ": there is no such part")
    end
    return { type = "application/wasm", data = database:sub(number * PER * PAGE + 1, (number + 1) * PER * PAGE) }
  end
end

--- What answers a request, of a cosmic whose core for wasm is `core`.
local function answering(core: string, say: function(line: string)): function(Server.Request): Server.Reply
  local file = files(core)
  return function(request: Server.Request): Server.Reply
    if request.method ~= "GET" and request.method ~= "HEAD" then
      return { status = 405, headers = { ["Allow"] = "GET, HEAD" }, body = "" }
    end
    local path = request.path:sub(2)
    -- /your/NAME is the same page for any name, which reads its own address: see cmd/cosmic/tabos/story.tl.
    if path == "" or path == "your" or path:find("^your[/-]") ~= nil then
      local host = request.headers["host"] or ""
      if named(host) ~= host then
        local asked = if request.query == "" then path else path .. "?" .. request.query end
        return { status = 307, headers = { ["Location"] = "http://" .. named(host) .. "/" .. asked, ["Cache-Control"] = "no-store" }, body = "" }
      end
      path = "index.html"
    end
    local found, why = file(path)
    if found == nil then
      say(tostring(why))
      return { status = 404, headers = { ["Content-Type"] = "text/plain" }, body = "not found\n" }
    end
    local headers: mut {string: string} = { ["Content-Type"] = found.type, ["Cache-Control"] = "no-cache",
      ["X-Content-Type-Options"] = "nosniff", ["Vary"] = "Accept-Encoding" }
    -- The frame of a drawn page, whose scripts run where the browser lets it connect to nothing: what sw.js of the page
    -- answers with where the desktop is published, as it has a service worker there alone.
    if path == "frame.html" and request.query == "held" then
      headers["Connection-Allowlist"] = "(response-origin)"
      return { status = 200, headers = headers, body = (found.data:gsub('<meta charset="utf%-8">', '%0<meta name="held">', 1)) }
    end
    local zipped = found.gzip
    if zipped ~= nil and Server.encoding(request.headers["accept-encoding"], { "gzip" }) == "gzip" then
      headers["Content-Encoding"] = "gzip"
      return { status = 200, headers = headers, body = zipped }
    end
    return { status = 200, headers = headers, body = found.data }
  end
end

--- Serves the desktop at `at`, with the core `core`, until a signal stops it: the exit code. `say` takes each line.
local function serve(at: ProxyLine.At, core: string, say: function(line: string)): integer
  local ok, why = Server.serve{
    listeners = { at.address },
    limits = { body_bytes = 1 },
    handle = answering(core, say),
    on_ready = function(_: {Net.Address}, _: Net.Server)
      say("the desktop is at http://" .. named(at.shown) .. "/ (Ctrl-C stops it)")
    end,
    on_error = function(trouble: string) say(trouble) end,
  }
  if ok == nil then
    say(tostring(why))
    return bare.undone
  end
  return bare.ok
end

--- A line of the verb's: what a client asked for may be in it.
local function say(line: string)
  bare.err("cosmic: desktop: " .. bare.escape(line, { strict_utf8 = true, keep_tab_newline = true }))
end

verb.spec = {
  name = "desktop",
  guide = "more quick tools",
  tests = { "cmd.cosmic.desktop_tool_test" },
  bare = true,
  parsed = function(read: verb_spec.Read): integer
    if #read.line.words > 0 then
      bare.err("cosmic: desktop: it takes no words, only --listen host:port")
      return 2
    end
    local at, astray = ProxyLine.listen(read.line.values["--listen"]!)
    if at == nil then
      bare.err("cosmic: desktop: " .. astray)
      return 2
    end
    local core, coreless = Embed.arch_core(WASM)
    if core == nil then
      say("this cosmic has no core for a browser: " .. coreless)
      return bare.undone
    end
    return serve(at, core.bytes, say)
  end,
  exits = "`desktop` serves until stopped: it exits 0 on a stop, 2 when it refuses the command line, and 5 where it cannot listen or this cosmic has no core for wasm.",
  passthrough = "it serves until stopped, so its exit status is the verdict (cmd/cosmic/desktop_tool_test.tl)",
}

return verb
