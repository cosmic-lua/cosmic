--- Stores the state a [`cosmic.tailnet`] node persists across restarts: its machine key, its node key, and the
--- control server URL it registered with, like Go's `tsnet` in `ipn.StateStore`. A store maps arbitrary string names
--- to string values, so an unregistered node key can be kept under its own name.
---
---     local store = Store.dir("/var/lib/worker/tailnet")
---     assert(store:write("example", "kept"))
---     assert(store:read("example") == "kept")
---
--- [`Store.dir`] saves all entries in one JSON file inside a directory, replacing the whole file on each write.
--- Because it holds secret keys, only its owner can read it. [`Store.memory`] keeps state in memory for an ephemeral
--- node that registers fresh on each start.
--- @public

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local sys = require("cosmic.sys")

--- Directory store filename and permissions (0600 for the file, 0700 for the directory) because the file holds secret
--- keys.
local STATE_FILE <const> = "tailnet.state"
local FILE_MODE <const> = 0x180
local DIR_MODE <const> = 0x1c0

local record Store
  --- State store mapping string names to string values. A program can provide its own (such as a database row or
  --- secret manager) when it does not use files.
  interface State
    --- Returns the string stored under `name`, false if absent, or nil and a [`Failure`] if the store cannot be read.
    read: function(State, name: string): (string | false) | (nil, Failure)
    --- Stores `value` under `name`, replacing any existing value. Returns true once stored.
    write: function(State, name: string, value: string): (true) | (nil, Failure)
  end
end

--- The store of [`Store.memory`].
local class Memory is Store.State
  --- Internal: what it holds.
  values: mut {string: string}

  function read(self, name: string): (string | false) | (nil, Failure)
    local value = self.values[name]
    if value == nil then return false end
    return value
  end

  function write(self, name: string, value: string): (true) | (nil, Failure)
    self.values[name] = value
    return true
  end
end

--- The store of [`Store.dir`].
local class Dir is Store.State
  --- Internal: the directory.
  path: string
  --- Internal: what the file held when last read or written; nil until read.
  mut values?: mut {string: string}

  --- Internal: loads and caches the file contents once. Both the directory ([`Fs.private_dir`]) and the file must
  --- belong to this user and be closed to others; keys another user could read or write are refused.
  function load(self): (mut {string: string}) | (nil, Failure)
    local values = self.values
    if values ~= nil then return values end
    local read: mut {string: string} = {}
    local there, gone = Fs.stat(self.path)
    if there == nil then
      if gone.errno ~= sys.ENOENT then
        return nil, Failure.within(gone, "tailnet: the state's directory")
      end
      self.values = read
      return read
    end
    local private, open = Fs.private_dir(self.path)
    if private == nil then return nil, Failure.within(open, "tailnet: the state's directory") end
    local file = self.path .. "/" .. STATE_FILE
    local st, why0 = Fs.stat(file)
    if st == nil and why0.errno ~= sys.ENOENT then
      return nil, Failure.within(why0, "tailnet: the state")
    end
    if st ~= nil then
      if st.kind ~= "file" then
        return nil, Failure.new("tailnet: the state is not a file", file)
      end
      if st.uid ~= sys.getuid() then
        return nil, Failure.new("tailnet: the state is owned by another user", file)
      end
      if (st.mode & 0x3f) ~= 0 then
        return nil, Failure.new("tailnet: the state is open to its group or others (chmod 600 it)", file)
      end
    end
    local text, why = Fs.read(file)
    if text == nil then
      if why.errno ~= sys.ENOENT then return nil, Failure.within(why, "tailnet: the state") end
    else
      local o, bad = Json.decode_object(text)
      if o == nil then
        return nil, Failure.within(bad, "tailnet: the state " .. self.path .. "/" .. STATE_FILE)
      end
      for name, value in pairs(o) do
        if value is string then read[name] = value end
      end
    end
    self.values = read
    return read
  end

  function read(self, name: string): (string | false) | (nil, Failure)
    local values, why = self:load()
    if values == nil then return nil, why end
    local value = values[name]
    if value == nil then return false end
    return value
  end

  function write(self, name: string, value: string): (true) | (nil, Failure)
    local values, why = self:load()
    if values == nil then return nil, why end
    local made, why2 = Fs.mkdirs(self.path, DIR_MODE)
    if made ~= nil then made, why2 = Fs.private_dir(self.path) end
    if made == nil then return nil, Failure.within(why2!, "tailnet: the state's directory") end
    local copy: mut {string: Json.Value} = {}
    for k, v in pairs(values) do
      copy[k] = v
    end
    copy[name] = value
    local text = assert(Json.encode(copy))
    -- Owner-only from creation because the file holds secret keys. Save durably so a power loss never leaves a
    -- truncated machine key or an older version after this returns.
    local saved, why3 = Fs.save(self.path .. "/" .. STATE_FILE, text, FILE_MODE)
    if saved == nil then return nil, Failure.within(why3, "tailnet: the state") end
    values[name] = value
    return true
  end
end

--- Returns a store backed by `tailnet.state` (mode 0600) in `path`, which is created (mode 0700) on the first write.
--- Nothing is read until a node reads from the store. Every read and write fails if the directory or file belongs to
--- another user or is open to others (a directory others can write or a file others can read). Parent directories are
--- not checked, so keep `path` under a directory that only its owner or root can modify.
function Store.dir(path: string): Store.State
  if path == "" then error("tailnet: a store's directory path must not be empty", 2) end
  local dir: Dir = { path = path, values = nil }
  return dir
end

--- Returns an in-memory store for an ephemeral node; its state is lost when the process exits.
function Store.memory(): Store.State
  local memory: Memory = { values = {} }
  return memory
end

return Store
