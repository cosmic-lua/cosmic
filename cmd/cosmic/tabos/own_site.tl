--- The tab's own site on its tailnet: the files of the desktop at port 80, and the list of them.

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local type Home = require("cmd.cosmic.tabos.home")
local type Net = require("cosmic.net")
local Page = require("cmd.cosmic.tabos.page")
local Poll = require("cosmic.poll")
local type Tailnet = require("cosmic.tailnet")
local Url = require("cosmic.url")

local WAIT <const> = Clock.seconds(20)

--- Whether `path` is of the programs' own home, which the tab's site never offers.
local function hidden(path: string): boolean
  return path:find("^%.") ~= nil or path:find("/.", 1, true) ~= nil
end

local class OwnSite
  page: Page.Page
  files: Home.Files
  mut listener?: Net.Acceptor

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
      if name ~= nil and not hidden(name) then real = self.files:real(Page.plain(name)) end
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
    self.page:event("log", { text = ("%s asked for /%s"):format(if peer ~= nil then peer.host or "?" else "?" end, path) })
  end

  --- Begins, at port 80 of `node`.
  function open(self, node: Tailnet.Node): (true) | (nil, Failure)
    local listener, why = node:listen(80)
    if listener == nil then return nil, why end
    self.listener = listener
    Poll.spawn(function()
      while self.listener == listener do
        local conn = listener:accept()
        if conn == nil then break end
        Poll.spawn(function()
          -- What a peer sends never ends the program.
          local ok, broke = pcall(self.answer, self, conn)
          if not ok then self.page:event("log", { text = tostring(broke) }) end
          local _, _ = conn:close()
        end)
      end
    end)
    return true
  end

  --- Ends, where it is there.
  function close(self)
    local listener = self.listener
    self.listener = nil
    if listener ~= nil then local _, _ = listener:close() end
  end
end

local record Module
  type OwnSite = OwnSite
end

--- The site of `files`, which is not there yet.
function Module.new(page: Page.Page, files: Home.Files): OwnSite
  local site: OwnSite = { page = page, files = files, listener = nil }
  return site
end

return Module
