--- `cosmic desktop`: serves the desktop that runs in a browser tab, the page of cmd/cosmic/static/desktop, with the
--- program that it runs: this cosmic, which is the tab's own node too ([`cmd.cosmic.tabos.main`]). The help page ([`cmd.cosmic.help.desktop`]) says
--- what it does.
---
--- The program is the bare core for wasm and the database that this cosmic carries, which the page asks for in parts
--- (`PartedBytes` of core/wasm/host.mjs). core/wasm/parts.mjs lays the parts out for a slow network, with what a start
--- reads in the first ones; here each lies where it is.

local Verb = require("cmd.cosmic.help.desktop")
local Array = require("cosmic.array")
local Defer = require("cosmic.defer")
local Embed = require("internal.build.embed")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local PageOnly = require("cmd.cosmic.page_only")
local Pages = require("cmd.cosmic.pages")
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
  --- Set where the path has no page, and this says so.
  lost?: boolean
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

--- This cosmic's own database, which programs in the tab can read: without the desktop that it may carry.
local function own(): (string) | (nil, Failure)
  local whole, why = Store.own_database()
  if whole == nil then return nil, why end
  local state, unread = rows_of("state.sealed")
  if state == nil then return nil, unread end
  if #state == 0 then return whole end
  local folder, unmade = Fs.mkdtemp("cosmic-desktop-")
  if folder == nil then return nil, unmade end
  local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(folder) end)
  local path = folder .. "/cosmic.db"
  local wrote, why2 = Fs.write(path, whole)
  if wrote == nil then return nil, why2 end
  local opened, why3 = Sqlite.open(path, { writable = true, create = false })
  if opened == nil then return nil, why3 end
  local cleared, why4 = opened:exec("DELETE FROM payload WHERE program = 'cosmic' AND path = 'desktop/state.sealed'; VACUUM")
  local closed, why5 = opened:close()
  if cleared == nil then return nil, why4 end
  if closed == nil then return nil, why5 end
  return Fs.read(path)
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

--- The pages to read ([`cmd.cosmic.pages`]) of this cosmic.
local function book_of(): (Pages.Book) | (nil, Failure)
  local databases = Store.databases()
  return Pages.read(Array.at(databases, #databases))
end

--- What gives each file, from the core `core`: the database is read once, and so are the pages to read.
local function files(core: string): function(path: string): (File) | (nil, Failure)
  local database: string? = nil
  local pages: Pages.Book? = nil
  return function(path: string): (File) | (nil, Failure)
    if path == "core.wasm" then return { type = "application/wasm", data = core } end
    if path == "launcher.bin" then
      local head, why = Embed.portable.prefix()
      if head == nil then return nil, Failure.new(why) end
      return { type = "application/octet-stream", data = head }
    end
    if path == "index.html" then return page() end
    if Pages.holds(path) then
      local book, why = pages, nil
      if book == nil then
        book, why = book_of()
        if book == nil then return nil, why end
        pages = book
      end
      local text, none = Pages.found(book, path)
      if text == nil then return nil, none end
      return { type = text.type, data = text.data, lost = text.lost }
    end
    local name = path:match("^cosmic/([%w.]+)$")
    if name == nil then return carried(path) end
    local whole = database
    if whole == nil then
      local read, why = own()
      if read == nil then return nil, why end
      whole, database = read, read
    end
    if name == "index.json" then
      local text, why = Json.encode({ size = #whole, page = PAGE, per = PER, start = 0, first = Json.array({}) })
      if text == nil then return nil, why end
      return { type = "application/json", data = text }
    end
    local number = math.tointeger(tonumber(name:match("^(%d%d?%d?%d?%d?)%.wasm$")))
    if number == nil or number * PER * PAGE >= #whole then
      return nil, Failure.new(path .. ": there is no such part")
    end
    return { type = "application/wasm", data = whole:sub(number * PER * PAGE + 1, (number + 1) * PER * PAGE) }
  end
end

--- Whether the page of the desktop answers an address, by the rules that the published site has too (`_redirects` beside the page). It reads its own address:
--- /your/NAME opens a scene of cmd/cosmic/tabos/story.tl, /invite the window that asks for an invite to the store, and /try/NAME an example.
local function answered(): function(address: string): boolean
  local patterns: mut {string} = {}
  for address in assert(carried("_redirects")).data:gmatch("\n(%S+) /index%.html 200") do
    patterns[#patterns + 1] = "^" .. address:gsub("%-", "%%-"):gsub(":%w+", "[^/]+") .. "$"
  end
  return function(address: string): boolean
    for _, pattern in ipairs(patterns) do
      if address:find(pattern) ~= nil then return true end
    end
    return false
  end
end

--- What answers a request, of a cosmic whose core for wasm is `core`.
local function answering(core: string, say: function(line: string)): function(Server.Request): Server.Reply
  local file, is_page = files(core), answered()
  return function(request: Server.Request): Server.Reply
    if request.method ~= "GET" and request.method ~= "HEAD" then
      return { status = 405, headers = { ["Allow"] = "GET, HEAD" }, body = "" }
    end
    local path = request.path:sub(2)
    if is_page(request.path) and not Pages.holds(path) then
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
    local zipped = found.gzip
    if zipped ~= nil and Server.encoding(request.headers["accept-encoding"], { "gzip" }) == "gzip" then
      headers["Content-Encoding"] = "gzip"
      return { status = 200, headers = headers, body = zipped }
    end
    return { status = if found.lost == true then 404 else 200 end, headers = headers, body = found.data }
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
    local elsewhere = PageOnly.refused("desktop", read.path[1] or "", say)
    if elsewhere ~= nil then return elsewhere end
    local refuse, word = Flags.refuser(Verb, "cosmic desktop", say), read.line.words[1]
    if word ~= nil then return refuse("no such command: " .. bare.shown(word)) end
    local at, astray = ProxyLine.listen(read.line.values["--listen"]!)
    if at == nil then return refuse(astray) end
    local core, coreless = Embed.arch_core(WASM)
    if core == nil then
      say("this cosmic has no core for a browser: " .. coreless)
      return bare.undone
    end
    return serve(at, core.bytes, say)
  end,
  exits = "`desktop` serves until stopped: it exits 0 on a stop, 2 when it refuses the command line, and 5 where it cannot listen or this cosmic has no core for wasm. Its other commands run only in a terminal of the desktop, and exit 5 elsewhere.",
  passthrough = "it serves until stopped, so its exit status is the verdict (cmd/cosmic/desktop_tool_test.tl)",
}

return verb
