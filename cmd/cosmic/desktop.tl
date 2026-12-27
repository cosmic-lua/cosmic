--- `cosmic desktop`: serves the desktop that runs in a browser tab, the page of cmd/cosmic/static/desktop, with the
--- program that it runs: this cosmic, which is the tab's own node too ([`cmd.cosmic.tabos.main`]). The help page ([`cmd.cosmic.help.desktop`]) says
--- what it does.
--- [`cmd.cosmic.desktop_site`] answers the requests.

local Verb = require("cmd.cosmic.help.desktop")
local Array = require("cosmic.array")
local DesktopSite = require("cmd.cosmic.desktop_site")
local Defer = require("cosmic.defer")
local Embed = require("internal.build.embed")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local PageOnly = require("cmd.cosmic.page_only")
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

--- What the core that a page runs is named by.
local WASM <const> = "wasi-wasm32"

local type File = DesktopSite.File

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

--- What the site is made of: the page and the database that this cosmic carries, which is read once.
local function source_of(core: string): DesktopSite.Source
  local database: string? = nil
  return {
    core = core,
    file = function(path: string): (File) | (nil, Failure)
      if path == "index.html" then return page() end
      return carried(path)
    end,
    database = function(): (string) | (nil, Failure)
      local held = database
      if held ~= nil then return held end
      local read, why = own()
      if read == nil then return nil, why end
      database = read
      return read
    end,
  }
end

--- Serves the desktop at `at`, with the core `core`, until a signal stops it: the exit code. `say` takes each line.
local function serve(at: ProxyLine.At, core: string, say: function(line: string)): integer
  local ok, why = Server.serve{
    listeners = { at.address },
    limits = { body_bytes = 1 },
    handle = DesktopSite.answering(source_of(core), say),
    on_ready = function(_: {Net.Address}, _: Net.Server)
      say("the desktop is at http://" .. DesktopSite.named(at.shown) .. "/ (Ctrl-C stops it)")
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
