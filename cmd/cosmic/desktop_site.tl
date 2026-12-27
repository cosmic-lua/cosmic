--- The site of the desktop, as `cosmic desktop` serves it ([`cmd.cosmic.desktop`]) and as [`desktop/dev.tl`] does while a person edits it: which file
--- answers an address, and the program that the page runs.
---
--- The program is a bare core for wasm and a database, which the page asks for in parts
--- (`PartedBytes` of core/wasm/host.mjs). core/wasm/parts.mjs lays the parts out for a slow network, with what a start
--- reads in the first ones; here each lies where it is.
--- @tree

local Array = require("cosmic.array")
local DocsBook = require("cmd.cosmic.docs_book")
local Embed = require("internal.build.embed")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Pages = require("cmd.cosmic.pages")
local Server = require("cosmic.http.server")
local Store = require("cosmic.store")

local record DesktopSite
  --- What is served at a path.
  record File
    type: string
    data: string
    gzip?: string
    --- Set where the path has no page, and this says so.
    lost?: boolean
  end
  --- Where the site comes from.
  record Source
    --- The file of the page at a path, or nil and why there is none.
    file: function(path: string): (File) | (nil, Failure)
    --- The database of the program. It is asked for at each request.
    database: function(): (string) | (nil, Failure)
    --- The core for wasm.
    core: string
  end
  --- Where a person finds the page served at `shown`.
  named: function(shown: string): string
  --- What answers a request. `say` takes each line of trouble.
  answering: function(source: Source, say: function(line: string)): function(Server.Request): Server.Reply
end

local type File = DesktopSite.File

--- The pages of a part, and the bytes of a page.
local PER <const>, PAGE <const> = 64, 4096
--- The address of this machine that a page is at by name: a browser gives a passkey to a page with a name alone, and keeps
--- the files of the two apart.
local LOOPBACK <const> = "^127%.0%.0%.1(:?%d*)$"

function DesktopSite.named(shown: string): string
  return (shown:gsub(LOOPBACK, "localhost%1"))
end

--- What this cosmic says of itself ([`cmd.cosmic.docs_book`]).
local function book_of(): (DocsBook.Book) | (nil, Failure)
  local databases = Store.databases()
  return DocsBook.read(Array.at(databases, #databases))
end

--- What gives each file, from `source`: the pages to read are read once.
local function files(source: DesktopSite.Source): function(path: string): (File) | (nil, Failure)
  local pages: DocsBook.Book? = nil
  return function(path: string): (File) | (nil, Failure)
    if path == "core.wasm" then return { type = "application/wasm", data = source.core } end
    if path == "launcher.bin" then
      local head, why = Embed.portable.prefix()
      if head == nil then return nil, Failure.new(why) end
      return { type = "application/octet-stream", data = head }
    end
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
    if name == nil then return source.file(path) end
    local whole, unread = source.database()
    if whole == nil then return nil, unread end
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
local function answered(source: DesktopSite.Source): function(address: string): boolean
  local patterns: mut {string} = {}
  for address in assert(source.file("_redirects")).data:gmatch("\n(%S+) /index%.html 200") do
    patterns[#patterns + 1] = "^" .. address:gsub("%-", "%%-"):gsub(":%w+", "[^/]+") .. "$"
  end
  return function(address: string): boolean
    for _, pattern in ipairs(patterns) do
      if address:find(pattern) ~= nil then return true end
    end
    return false
  end
end

function DesktopSite.answering(source: DesktopSite.Source, say: function(line: string)): function(Server.Request): Server.Reply
  local file, is_page = files(source), answered(source)
  return function(request: Server.Request): Server.Reply
    if request.method ~= "GET" and request.method ~= "HEAD" then
      return { status = 405, headers = { ["Allow"] = "GET, HEAD" }, body = "" }
    end
    local path = request.path:sub(2)
    if is_page(request.path) and not Pages.holds(path) then
      local host = request.headers["host"] or ""
      if DesktopSite.named(host) ~= host then
        local asked = if request.query == "" then path else path .. "?" .. request.query end
        return { status = 307, headers = { ["Location"] = "http://" .. DesktopSite.named(host) .. "/" .. asked, ["Cache-Control"] = "no-store" }, body = "" }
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

return DesktopSite
