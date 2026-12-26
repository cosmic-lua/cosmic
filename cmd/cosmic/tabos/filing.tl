--- The files of the desktop, as the page reads, lists and saves them.

local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local type Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local type Page = require("cmd.cosmic.tabos.page")

local type Ask = {string: Json.Value}

local class Filing
  page: Page.Page
  files: Home.Files

  --- What `saved` is for the page, which hears of a change also where it comes from here.
  function told(self, saved: Home.Saved): Ask
    self.page:event("files", {})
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

  --- Lists them.
  function list(self, _ask: Ask): (Ask) | (nil, Failure)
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
  end

  --- Reads one: the page takes it as a Blob from the file that is named here.
  function read(self, ask: Ask): (Ask) | (nil, Failure)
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
  end

  --- Writes, moves and erases what the page changed.
  function save(self, ask: Ask): (Ask) | (nil, Failure)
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
  end

  --- Has the version of a file back that the person had.
  function undo(self, ask: Ask): (Ask) | (nil, Failure)
    local path = ask["path"]
    if not (path is string) then return nil, Failure.new("undo takes a path") end
    local saved, why = self.files:undo(path)
    if saved == nil then return nil, why end
    return self:told(saved)
  end
end

local record Module
  type Filing = Filing
  --- What it answers the page, by the request's name.
  DOES: {string: function(self: Filing, ask: Ask): (Ask) | (nil, Failure)}
end

Module.DOES = { files = Filing.list, read = Filing.read, save = Filing.save, undo = Filing.undo }

--- What does the page's work with `files`.
function Module.new(page: Page.Page, files: Home.Files): Filing
  local filing: Filing = { page = page, files = files }
  return filing
end

return Module
