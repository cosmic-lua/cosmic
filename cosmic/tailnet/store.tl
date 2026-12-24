--- Where a [`cosmic.tailnet`] node keeps what it must find again when
--- it starts once more: its machine key and its node key, the URL of the
--- control server it registered with, as Go's `tsnet` keeps them in its
--- `ipn.StateStore`. A store holds strings by name, and takes any name:
--- a node key that control has yet to register is kept under one of its own.
---
---     local store = Store.dir("/var/lib/worker/tailnet")
---     assert(store:write("example", "kept"))
---     assert(store:read("example") == "kept")
---
--- [`Store.dir`] keeps every name in one JSON file of a directory, written
--- whole and in place of the last each time, readable by its owner alone:
--- it holds secret keys. [`Store.memory`] keeps them in the process,
--- for an ephemeral node, which registers afresh each time it starts.
--- @public

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local sys = require("cosmic.sys")

--- The file of a directory store, and its mode and its directory's
--- (0600 and 0700): it holds secret keys.
local STATE_FILE <const> = "tailnet.state"
local FILE_MODE <const> = 0x180
local DIR_MODE <const> = 0x1c0

local record Store
  --- What a node keeps its state in: strings by name. A program may give
  --- its own (a database row, a secret manager) where it keeps no files.
  interface State
    --- The string kept under `name`; false where none is, nil and a
    --- [`Failure`] where the store cannot be read.
    read: function(State, name: string): (string | false) | (nil, Failure)
    --- Keeps `value` under `name`, in place of what was there: true once
    --- it is kept.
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

  --- Internal: what the file holds, read once. The directory must be
  --- this user's and closed to others ([`Fs.private_dir`]), and the file
  --- this user's and closed to others too: keys another user could have
  --- written, or could read, are refused.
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
    -- The file holds secret keys: its owner's alone, from the moment it is made.
    -- Synced before the rename, as Go's atomicfile is: a crash never
    -- leaves a cut file in place of the machine key.
    local file, why3 = Fs.create(self.path .. "/" .. STATE_FILE, FILE_MODE)
    if file == nil then return nil, Failure.within(why3, "tailnet: the state") end
    local ok, why4 = file:write(text)
    if ok ~= nil then ok, why4 = file:sync() end
    if ok ~= nil then ok, why4 = file:close() end
    if ok == nil then
      local _, _ = file:abort()
      return nil, Failure.within(why4!, "tailnet: the state")
    end
    values[name] = value
    return true
  end
end

--- A store in the directory `path`, made (mode 0700) on the first write:
--- its file is `tailnet.state` (mode 0600). Nothing is read until a
--- node reads it. A directory or file of another user's, or open to
--- others (a directory others may write, a file others may read), fails
--- each read and write. The directories above it are not checked: keep
--- it under one only its owner (or root) may change.
function Store.dir(path: string): Store.State
  if path == "" then error("tailnet: a store's directory is a path", 2) end
  local dir: Dir = { path = path, values = nil }
  return dir
end

--- A store held in the process alone, which a node forgets when the
--- process ends: an ephemeral node's.
function Store.memory(): Store.State
  local memory: Memory = { values = {} }
  return memory
end

return Store
