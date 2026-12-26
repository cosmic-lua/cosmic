--- The desktop as a whole, kept elsewhere: at the server of `cosmic desktop store`, saved as it changes, and in a cosmic that carries it.
--- The story is here too, as another desktop that comes in place of this one has its own.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local type Page = require("cmd.cosmic.tabos.page")
local type Stored = require("cmd.cosmic.tabos.store")
local Story = require("cmd.cosmic.tabos.story")

local type Ask = {string: Json.Value}

--- How long after one look for something to store comes the next.
local SAVE_EVERY <const> = Clock.seconds(60)

local class Saving
  page: Page.Page
  --- The directory that the desktop is in.
  data: string
  keys: Home.Keys
  files: Home.Files
  --- What it tells whoever begins, read anew once another desktop is in place of this one.
  mut story: Story.Story
  --- The stored desktop, once something asks for it; why its last save did not work, "" where it did; and whether another device saved apart.
  mut stored?: Stored.Store
  mut unsaved: string
  mut split: boolean
  --- Whether the store could not be asked for that, or not be followed: the next save asks again, also where nothing changed here.
  mut unsure: boolean

  --- What this desktop has at the server that keeps it for the person's other devices.
  function store(self): Stored.Store
    local there = self.stored
    if there ~= nil then return there end
    -- Opened when it is asked for: what it brings is not to hold up a start.
    local Store = require("cmd.cosmic.tabos.store")
    local made = Store.of(self.keys, self.files, self.data, "/tmp", Env.get("TAB_STORE") or Store.ORIGIN,
      function(method: string, url: string, headers: {string: string}, body: string): (Stored.Reply) | (nil, Failure)
        local heads: mut {string: Json.Value} = {}
        for name, value in pairs(headers) do
          heads[name] = value
        end
        local got, why = self.page:question("web", { method = method, url = url, headers = heads, body = Codec.base64(body), bytes = true, raw = true })
        if got == nil then return nil, why end
        local bytes, bad = Codec.unbase64(Json.string_of(got["body"]) or "")
        if bytes == nil then return nil, bad end
        return { status = Json.integer_of(got["status"]) or 0, body = bytes }
      end)
    self.stored = made
    return made
  end

  --- Saves what changed, where the desktop is stored. Where another device saved since, the page asks the person which one goes on, and
  --- nothing is saved until then.
  function save(self)
    if self.split or self.keys:kept("store.on") == "" then return end
    local Store = require("cmd.cosmic.tabos.store")
    local newer: Stored.Save? = nil
    local saved, why = Store.save(self:store(), false)
    if saved ~= nil then newer = saved.newer end
    if saved ~= nil and newer == nil and self.unsure then
      local news, bad = Store.look(self:store())
      if news == nil then
        if self.unsaved == "" then
          self.page:event("log", { text = "The store does not answer: " .. bad.message })
        end
        self.unsaved = bad.message
        return
      end
      newer = news.newer
    end
    if saved == nil then
      if self.unsaved == "" then
        self.page:event("log", { text = "The desktop was not saved in the store: " .. why.message })
      end
      self.unsaved = why.message
      return
    end
    self.unsaved, self.unsure = "", false
    if newer ~= nil and not self.split then
      self.split = true
      self.page:event("store", {})
    end
  end

  --- What the page asks of the store by itself. `id`: the short name of the desktop, stored or not. `stands`: whether the desktop is `stored`, and is `on`: its passkey opens it. `feedback`: what one is told of feedback, and of an invite that was asked for. `look`: whether another device saved since, when, and whether something changed here. `save`: saves
  --- what changed. `settle`: `theirs` goes on, or this one. `stay`: a `settle` that has not ended changes nothing, and `stopped` is
  --- whether there was one. `door`: the passkey of `secret` opens it too, and `due` comes before
  --- that passkey locks this tab. What the person is to be told is `said`, which a `settle` before a `reload` leaves for the `look` after it.
  function keep(self, ask: Ask): (Ask) | (nil, Failure)
    local what = ask["what"]
    if what == "id" then
      local id, why = require("cmd.cosmic.tabos.carry").id(self.keys)
      if id == nil then return nil, why end
      return { on = self.keys:kept("store.on") ~= "", id = id }
    end
    if what == "feedback" then
      -- Every start asks this. A desktop that never asked for an invite loads nothing for it: a part of cosmic that cannot load ends the node.
      if self.keys:kept("store.on") == "" and self.keys:kept("store.ask") == "" then
        return { on = false }
      end
      local said, why = require("cmd.cosmic.tabos.feedback").news(self:store())
      if said == nil then return nil, why end
      return { on = self.keys:kept("store.on") ~= "", said = said }
    end
    if self.keys:kept("store.on") == "" then return { on = false } end
    if what == "stands" then return { on = self.keys:kept("store.due") == "", stored = true } end
    if what == "save" then
      self:save()
      return { on = true }
    end
    local Store = require("cmd.cosmic.tabos.store")
    if what == "look" then
      local news, why = Store.look(self:store())
      if news == nil then
        -- The next save finds it again, and has the page ask.
        self.split, self.unsure = false, true
        return nil, why
      end
      local said, why2 = Store.said(self:store(), false)
      if said == nil then return nil, why2 end
      local newer = news.newer
      self.split = newer ~= nil
      if newer == nil then return { on = true, said = said } end
      return { on = true, newer = true, at = newer.at, changed = news.changed, said = said }
    elseif what == "door" then
      local secret = Codec.unbase64(Json.string_of(ask["secret"]) or "")
      if secret == nil or #secret ~= 32 then
        return nil, Failure.new("a door takes a passkey's secret")
      end
      local ok, why = Store.door(self:store(), secret)
      if ok == nil then return nil, why end
      ok, why = Store.called(self:store(), Json.string_of(ask["title"]) or "")
      if ok == nil then return nil, why end
      return { on = true }
    end
    if what == "stay" then
      return { on = true, stopped = Store.stay(self:store()) }
    elseif what == "due" then
      local ok, why = Store.due(self:store())
      if ok == nil then return nil, why end
      return { on = true }
    end
    local theirs = ask["theirs"] == true
    local aside, why = Store.settle(self:store(), theirs, (if theirs then "before-" else "elsewhere-" end) .. (Json.string_of(ask["stamp"]) or ""))
    self.split, self.unsure = false, aside == nil
    if aside == nil then return nil, why end
    local said, why2 = Store.said(self:store(), ask["reload"] == true)
    if said == nil then return nil, why2 end
    if theirs then self.story = Story.open(self.keys, self.files) end
    self.page:event("files", {})
    return { on = true, said = said, aside = Json.array(table.move(aside.paths, 1, #aside.paths, 1, {})) }
  end

  --- Makes a cosmic with all that is kept here in it, `cosmic` in the directory `work`, where the page put its `launcher` and its
  --- database `cosmic.db`: the key that opens it.
  function download(self, work: string): (Ask) | (nil, Failure)
    -- Opened when one is asked for, as the desktop's server is.
    local Carry = require("cmd.cosmic.tabos.carry")
    local _ <close> = Defer.new(function()
      for _, name in ipairs({ "launcher", "cosmic.db" }) do
        local _, _ = Fs.remove(work .. "/" .. name)
      end
    end)
    local key, why = Carry.key()
    if key == nil then return nil, why end
    local id, why4 = Carry.id(self.keys)
    if id == nil then return nil, why4 end
    local sealed, why2 = Carry.sealed(self.data, work, key, id)
    if sealed == nil then return nil, why2 end
    local ok, why3 = Carry.program(work .. "/launcher", work .. "/cosmic.db", sealed, work .. "/cosmic")
    if ok == nil then
      local _, _ = Fs.remove(work .. "/cosmic")
      return nil, why3
    end
    return { key = key, file = work .. "/cosmic" }
  end

  --- Whether nothing is kept here yet, once what did not come whole is gone.
  function empty(self): (boolean) | (nil, Failure)
    local settled, why0 = Home.settle(self.keys, self.files)
    if settled == nil then return nil, why0 end
    for _, one in ipairs({ { db = self.keys.db, name = "keep" }, { db = self.files.db, name = "file" } }) do
      local rows, why = one.db:rows("SELECT 1 FROM " .. one.name .. " LIMIT 1")
      if rows == nil then return nil, why end
      if #rows > 0 then return false end
    end
    return true
  end

  --- Opens with `key` the desktop in the file `state.sealed` of the directory `work`, which `name` names, where nothing is kept
  --- yet. With no name it only tries the key, and says that desktop's id.
  function unpack(self, work: string, key: string, name?: string): (Ask) | (nil, Failure)
    local Carry = require("cmd.cosmic.tabos.carry")
    local path = work .. "/state.sealed"
    local sealed, why = Fs.read(path)
    if sealed == nil then return nil, why end
    local _, _ = Fs.remove(path)
    local empty, why2 = self:empty()
    if empty == nil then return nil, why2 end
    if not empty then return nil, Failure.new("this browser has a desktop here already") end
    if name == nil then
      local id, why4 = Carry.opens(sealed, key)
      if id == nil then return nil, why4 end
      return { id = id }
    end
    local ok, why3 = Carry.open(sealed, key, name, self.data, work)
    if ok == nil then return nil, why3 end
    self.story = Story.open(self.keys, self.files)
    self.page:event("files", {})
    return {}
  end

  --- Saves again and again, until its task ends.
  function goes_on(self)
    while Clock.sleep(SAVE_EVERY) do
      -- What goes wrong in one is no end of the tab.
      local ok, why = pcall(self.save, self)
      if not ok then
        self.page:event("log", { text = "The desktop was not saved in the store: " .. tostring(why) })
      end
    end
  end
end

local record Module
  type Saving = Saving
  --- What it answers the page, by the request's name.
  DOES: {string: function(self: Saving, ask: Ask): (Ask) | (nil, Failure)}
end

Module.DOES = {
  store = function(self, ask): (Ask) | (nil, Failure)
    return self:keep(ask)
  end,
  story = function(self, ask): (Ask) | (nil, Failure)
    return self.story:act(ask)
  end,
  download = function(self, ask): (Ask) | (nil, Failure)
    local work = ask["work"]
    if not (work is string) then return nil, Failure.new("download takes a directory") end
    return self:download(work)
  end,
  empty = function(self, _ask): (Ask) | (nil, Failure)
    local empty, why = self:empty()
    if empty == nil then return nil, why end
    return { empty = empty }
  end,
  unpack = function(self, ask): (Ask) | (nil, Failure)
    local work, key, name = ask["work"], ask["key"], ask["name"]
    if not (work is string) or not (key is string) or not (name is string or name == nil) then
      return nil, Failure.new("unpack takes a directory, a key and maybe a name")
    end
    return self:unpack(work, key, name)
  end,
}

--- What saves the desktop of `keys` and `files`, which are in the directory `data`.
function Module.new(page: Page.Page, data: string, keys: Home.Keys, files: Home.Files): Saving
  local saving: Saving = { page = page, data = data, keys = keys, files = files, story = Story.open(keys, files), stored = nil, unsaved = "", split = false, unsure = false }
  return saving
end

return Module
