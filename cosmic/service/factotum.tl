--- @public
--- The keys of a person as a service, as `factotum` is in Plan 9: a program can add a key and see which ones there are, and
--- no file gives the secret back.
---
---     assert(Service.run("factotum", function(): (Service.At) | (nil, Failure)
---       local keys, why = Factotum.open(path)
---       if keys == nil then return nil, why end
---       return keys.at
---     end))
---
--- The folder has:
---
--- - `README`: what the service is for, and how to use it.
--- - `ctl`: a read lists the keys, one on each line, with `null` for each secret. A write of such a line with its secret
---   adds a key. The `!` in a name says that the value is secret.
---
---       key {"proto":"header","host":"api.openai.com","!key":"sk-..."}
---
--- - `env`: the variables that a program needs to send `key:HOST` in place of a key, as a shell reads them, once
---   [`Keys.proxy`] has started the proxy that puts the keys in. It is empty before.
--- - `needkey`: a read waits for the next key that is missing, and gives it as a JSON object on a line:
---   `{"proto":"header","host":"api.openai.com"}`. Each program that has the file open gets each line.
---
--- A key is for one host, and a host has at most one. `ctl` refuses a key for a host that has one, and it deletes none:
--- otherwise a program could put its own key in the place of the person's. [`Keys.delete`] is for the page, the app or the
--- command that the person uses.
---
--- The code that connects to a host asks for the key with [`Keys.need`], and puts it into the request. The `proto` says how
--- the secret is used: `header` is for one that goes into a header of an HTTP request, such as an API key or a password.
--- `oauth` is a sign-in that `cosmic agent` keeps here ([`Keys.change_sign_in`]), which `ctl` lists and does not take.
---
--- On a computer, `cosmic machine` runs this service for the person's own keys ([`Factotum.path`]), with the proxy. Its
--- programs have the files at `/mnt/factotum`, and other programs of the person at the socket `factotum` of
--- [`Service.sockets`].
---
--- The keys are in an SQLite database, which only its owner can read. It is not encrypted.

local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local type MachineKeys = require("internal.cosmic.machine_keys")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Sqlite = require("cosmic.sqlite")
local type Directory = require("cosmic.directory")

local README <const> = [[
factotum holds your API keys and passwords. A program can use a key, but no file here gives the secret back.

  cat ctl       list the keys, without the secrets
  cat env       list the variables that a program needs to use a key, if it does not have them
  cat needkey   wait for keys that are missing, one JSON object on each line

To add a key, write a whole line to ctl:

  echo 'key {"proto":"header","host":"api.openai.com","!key":"sk-..."}' > ctl

A host has one key. ctl does not replace or delete a key.

To use a key, send key:HOST in place of it, over https, to that host alone:

  curl -H 'Authorization: Bearer key:api.openai.com' https://api.openai.com/v1/models

It can also be in the headers X-Api-Key and X-Goog-Api-Key, or the user or password of a Basic header.
The host is one at port 443, and the key has 16 or more visible ASCII characters and no space.
A program that cosmic machine started has the variables of env. Start another one with them:

  (set -a; . ./env; curl ...)

A key with the proto "oauth" is a sign-in of cosmic agent, and key:HOST does not use it yet.

In a web page, a request that needs a missing key waits while a program has needkey open. It goes on
when the key is added, and fails when the last program closes needkey. On a computer, such a request
goes to the host as it is, and nothing waits.
]]

--- The schema, one step for each version ([`Sqlite.Handle.migrate`]).
local STEPS <const>: {Sqlite.Migration} = {
  "CREATE TABLE keys (host TEXT PRIMARY KEY, proto TEXT NOT NULL, secret TEXT NOT NULL) STRICT, WITHOUT ROWID;",
}

local CLOSED <const> = "the database of the keys is closed"
local FORM <const> = [[key {"proto":"header","host":"HOST","!key":"SECRET"}]]

--- A host whose key is missing, while requests wait for it.
local record Missing
  --- The number of requests that wait.
  mut waits: integer
  --- Whether the last reader of `needkey` closed it meanwhile.
  mut refused: boolean
end

--- Returns `host` as [`Keys.hosts`] has it: in lower case, and with a port only if that is not 443.
local function name_of(host: string): (string) | (nil, Failure)
  local name, port = host:lower():match("^([%w.-]+):?(%d*)$")
  if name == nil or (port == "" and host:sub(-1) == ":") then
    return nil, Failure.new("a key is for the name of a host, such as api.example.com")
  end
  if port == "" then return name end
  local number = math.tointeger(tonumber(port))
  if number == nil or number < 1 or number > 65535 then
    return nil, Failure.new("the port of a host is a number from 1 to 65535")
  end
  return if number == 443 then name else ("%s:%d"):format(name, number) end
end

--- Returns the host and the secret of a key that can be kept. A Failure does not have the secret.
local function checked(host: string, secret: string): (string, string) | (nil, Failure)
  if secret:find("%c") ~= nil then
    return nil, Failure.new("the secret has a control character, such as a line break: write it without that")
  end
  local name, unnamed = name_of(host)
  if name == nil then return nil, unnamed end
  return name, secret
end

--- Reads the JSON of a line of `ctl`, and returns the host and the secret. A Failure has no text of the line, because any part
--- of a line that is wrong can be the secret.
local function read_key(text: string): (string, string) | (nil, Failure)
  local given, _ = Json.decode_object(text)
  if given == nil then return nil, Failure.new("the key is not a JSON object: write " .. FORM) end
  for name in pairs(given) do
    if name ~= "proto" and name ~= "host" and name ~= "!key" then
      return nil, Failure.new("a key has proto, host and !key, and nothing else: write " .. FORM)
    end
  end
  local host, secret = given["host"], given["!key"]
  if given["proto"] ~= "header" then
    return nil, Failure.new('the proto of a key is "header": write ' .. FORM)
  end
  if not (host is string) then return nil, Failure.new("the key has no host: write " .. FORM) end
  if not (secret is string) or secret == "" then
    return nil, Failure.new("the key has no secret in !key: write " .. FORM)
  end
  return checked(host, secret)
end

--- Returns what `needkey` and `ctl` say of the key for `host`, without the last brace.
local function shown(host: string, proto: string): string
  return '{"proto":' .. Json.quote(proto) .. ',"host":' .. Json.quote(host)
end

--- Fails each request that waits for a key of `missing`.
local function refuse(missing: mut {string: Missing}, changed: Poll.Notifier)
  for host, one in pairs(missing) do
    one.refused = true
    missing[host] = nil
  end
  changed:notify_all()
end

--- A host that has a key, and how the key is used.
local record Held
  --- Its name, with a port if that is not 443.
  host: string
  --- `header` or `oauth`.
  proto: string
end

--- The keys, in an open database.
local class Keys
  --- The folder, for [`Service.run`] or [`Service.folder`].
  at: Service.At
  --- The database. Leave it to the functions here.
  db: Sqlite.Handle
  --- The hosts whose key is missing. Leave them to the functions here.
  missing: mut {string: Missing}
  --- What each open `needkey` has to say. Leave them to the functions here.
  readers: mut {Service.Log: boolean}
  --- Wakes the requests that wait for a key.
  changed: Poll.Notifier
  --- The variables of the proxy, once [`Keys.proxy`] has started it. Leave them to the functions here.
  env: mut {string: string}
  --- What puts the keys in, once [`Keys.proxy`] has started it. Leave it to the functions here.
  mut puts?: MachineKeys.Keys
  --- Whether the database is closed.
  mut closed: boolean

  --- Returns the hosts that have a key, in order. Returns nil and a Failure if the database fails.
  function hosts(self): ({Held}) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    return self.db:map("SELECT host, proto FROM keys ORDER BY host", nil, function(row: Sqlite.Row): Held
      return { host = row:text(1), proto = row:text(2) }
    end)
  end

  --- Adds `secret` as the key for `host`, as a line of `ctl` does. Returns nil and a Failure if the host has a key, if no key
  --- can be for it, or if the database fails.
  function add(self, host: string, secret: string): (true) | (nil, Failure)
    local name, unfit = checked(host, secret)
    if name == nil then return nil, unfit end
    if secret == "" then return nil, Failure.new("the secret is empty") end
    if self.closed then return nil, Failure.new(CLOSED) end
    local added, unadded = self.db:run("INSERT INTO keys (host, proto, secret) VALUES (?1, 'header', ?2) ON CONFLICT (host) DO NOTHING", { name, secret })
    if added == nil then return nil, unadded end
    -- A request can wait for a key that another process added.
    local is_new = self.db:changes() > 0
    self.changed:notify_all()
    if not is_new then return nil, Failure.new(name .. " has a key already: it is not replaced") end
    return true
  end

  --- Returns what [`change_sign_in`] put there for `host`, or false if it has no sign-in. Returns nil and a Failure if the
  --- database fails.
  function sign_in(self, host: string): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    local row, unread = self.db:one("SELECT secret FROM keys WHERE host = ?1 AND proto = 'oauth'", { host })
    if row ~= nil then return row:text(1) end
    if unread ~= nil then return nil, unread end
    return false
  end

  --- Puts what `change` returns in place of the sign-in to `host`. `change` receives the one that is there, or false. It can
  --- wait for the network: until it returns, no other process changes a key, so a token that renews only once is used once.
  --- Returns nil and a Failure if `change` does, if the host has a key that is no sign-in, or if the database fails.
  ---
  --- TODO: renew the sign-in here and put its token in for `key:HOST`, once the file `signin` is there.
  function change_sign_in(self, host: string, change: function(kept: string | false): (string) | (nil, Failure)): (true) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    return self.db:transact(function(): (true) | (nil, Failure)
      local kept, unread = self:sign_in(host)
      if kept == nil then return nil, unread end
      local now, unchanged = change(kept)
      if now == nil then return nil, unchanged end
      local put, unput = self.db:run("INSERT INTO keys (host, proto, secret) VALUES (?1, 'oauth', ?2) " ..
          "ON CONFLICT (host) DO UPDATE SET secret = excluded.secret WHERE proto = 'oauth'", { host, now })
      if put == nil then return nil, unput end
      if self.db:changes() == 0 then
        return nil, Failure.new(host .. " has a key already: it is not replaced")
      end
      return true
    end)
  end

  --- Returns the secret for `host`, a name with a port if that is not 443, or false if there is none or only a sign-in.
  --- Returns nil and a Failure if the database fails.
  function find(self, host: string): (string | false) | (nil, Failure)
    local name, unnamed = name_of(host)
    if name == nil then return nil, unnamed end
    if self.closed then return nil, Failure.new(CLOSED) end
    local row, unread = self.db:one("SELECT secret FROM keys WHERE host = ?1 AND proto = 'header'", { name })
    if row ~= nil then return row:text(1) end
    if unread ~= nil then return nil, unread end
    return false
  end

  --- Starts a proxy on this computer's loopback that puts the keys into the requests of programs, and returns the variables
  --- that a program needs to use it. A program sends `key:HOST` in place of the key, as [`cosmic.machine`] has it for
  --- [`Machine.Key`]. A key that is added or deleted counts from the next connection on. The variables have a password, because
  --- each user of this computer can connect to the proxy. [`close`] ends it. A second call returns the same variables.
  --- Returns nil and a Failure if the proxy cannot start.
  function proxy(self): ({string: string}) | (nil, Failure)
    if self.puts ~= nil then return self.env end
    if self.closed then return nil, Failure.new(CLOSED) end
    local made, unmade = require("internal.cosmic.machine_keys").open(function(_: string, _: string, _?: string)
    end, function(host: string): (string | false) | (nil, Failure) return self:find(host) end)
    if made == nil then return nil, unmade end
    self.puts = made
    for name, value in pairs(made.env) do
      self.env[name] = value
    end
    return self.env
  end

  --- Returns the secret for `host`, a name with a port if that is not 443. If there is none, it waits until `ctl` takes one,
  --- while a program has `needkey` open. Returns nil and a Failure if no program has it open, if the last one closes it, if
  --- the database fails, or if the wait is cancelled. The wait does not see a key that another process adds.
  ---
  --- TODO: fail at once if the host has a sign-in, for which `ctl` takes no key, once the file `signin` is there.
  function need(self, host: string): (string) | (nil, Failure)
    local name, unnamed = name_of(host)
    if name == nil then return nil, unnamed end
    local waiting: Missing? = nil
    local _ <close> = Defer.new(function()
      local mine = waiting
      if mine == nil then return end
      mine.waits = mine.waits - 1
      if mine.waits == 0 and self.missing[name] == mine then self.missing[name] = nil end
    end)
    while true do
      local secret, unread = self:find(name)
      if secret == nil then return nil, unread end
      if secret ~= false then return secret end
      -- The query can have waited for the lock of another connection, and the keys can have been closed meanwhile.
      if self.closed then return nil, Failure.new(CLOSED) end
      local mine = waiting
      if next(self.readers) == nil or (mine ~= nil and mine.refused) then
        return nil, Failure.new("there is no key for " .. name .. ": write a line such as " .. FORM .. " to the file ctl of factotum")
      end
      if mine == nil then
        local there = self.missing[name]
        if there == nil then
          there = { waits = 0, refused = false }
          self.missing[name] = there
          for log in pairs(self.readers) do
            log:append(shown(name, "header") .. "}\n")
          end
        end
        there.waits = there.waits + 1
        waiting = there
      end
      local woken, why = self.changed:wait()
      if woken == nil then return nil, why end
    end
  end

  --- Deletes the key for `host`, and returns whether there was one. Nothing of it stays in the database file. A program can
  --- then add another.
  function delete(self, host: string): (boolean) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    local name, unnamed = name_of(host)
    if name == nil then return nil, unnamed end
    local gone, why = self.db:run("DELETE FROM keys WHERE host = ?1", { name })
    if gone == nil then return nil, why end
    return self.db:changes() > 0
  end

  --- Ends the proxy and closes the database. Each request that waits fails, and so does each later use of a key. A second
  --- close does nothing.
  function close(self): (true) | (nil, Failure)
    self.closed = true
    local puts = self.puts
    self.puts = nil
    if puts ~= nil then puts:drop() end
    refuse(self.missing, self.changed)
    return self.db:close()
  end
end

local record Factotum
  --- Returns `host` as [`Keys.hosts`] has it: in lower case, and with a port only if that is not 443. Returns nil and a
  --- Failure if no key can be for it.
  name_of: function(host: string): (string) | (nil, Failure)
  --- The keys, as [`Factotum.open`] gives them.
  type Keys = Keys
  --- A host that has a key, as [`Keys.hosts`] gives it.
  type Held = Held
  --- A host whose key is missing, in [`Keys.missing`].
  type Missing = Missing
end

Factotum.name_of = name_of

--- Returns the path of the person's own keys, `cosmic/keys.db` in the configuration directory that `env` names, or nil if it
--- names no home directory.
function Factotum.path(env: function(string): string?): string?
  local base = env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) ~= "/" then
    local home = env("HOME") or ""
    if home:sub(1, 1) ~= "/" then return nil end
    base = home .. "/.config"
  end
  return base .. "/cosmic/keys.db"
end

--- Opens the keys in the database file `path`, in a task of [`Poll.run`]. Makes the file and its folder if they are missing.
--- Returns nil and a Failure if the database cannot be opened, or if its schema cannot be brought up to date.
function Factotum.open(path: string): (Factotum.Keys) | (nil, Failure)
  local made, unmade = Fs.mkdirs(Fs.dirname(path), 0x1c0)
  if made == nil then return nil, unmade end
  local db, why = Sqlite.open(path, { writable = true, mode = 0x180 })
  if db == nil then return nil, why end
  local function ready(): (true) | (nil, Failure)
    -- Without it, the bytes of a deleted key stay in a free part of the file.
    local set, unset = db:exec("PRAGMA secure_delete = ON")
    if set == nil then return nil, unset end
    local version, old = db:migrate(STEPS)
    if version == nil then return nil, old end
    return true
  end
  local usable, unusable = ready()
  if usable == nil then
    local _, _ = db:close()
    return nil, unusable
  end

  local missing: mut {string: Missing} = {}
  local readers: mut {Service.Log: boolean} = {}
  local changed = Poll.notifier()

  local function follow(_: Directory.How): Directory.Open
    -- Each reader has the lines from its first on, so a read that was cancelled can be made again.
    local log = Service.log()
    for host in pairs(missing) do
      log:append(shown(host, "header") .. "}\n")
    end
    readers[log] = true
    return {
      read = function(at: integer, count: integer): (string) | (nil, Failure)
        return log:read(at, count)
      end,
      close = function(_: boolean): true
        readers[log] = nil
        if next(readers) == nil then refuse(missing, changed) end
        return true
      end,
    }
  end

  local env: mut {string: string} = {}
  local function variables(): string
    local lines: mut {string} = {}
    for name, value in pairs(env) do
      lines[#lines + 1] = name .. "='" .. value:gsub("'", "'\\''") .. "'\n"
    end
    table.sort(lines)
    return table.concat(lines)
  end

  -- The files belong to the keys, and use them.
  local made_keys: mut {Keys} = {}
  local function listed(): string
    local hosts, unread = made_keys[1]!:hosts()
    if hosts == nil then error(unread.message, 0) end
    local lines: mut {string} = {}
    for i, one in ipairs(hosts) do
      lines[i] = "key " .. shown(one.host, one.proto) .. ',"!key":null}\n'
    end
    return table.concat(lines)
  end

  local function takes(verb: string, rest: string): (true) | (nil, Failure)
    -- A word that is no command can be a secret, so the Failure does not have it.
    if verb ~= "key" then return nil, Failure.new("ctl only adds keys: write " .. FORM) end
    local host, secret = read_key(rest)
    if host == nil then return nil, secret end
    return made_keys[1]!:add(host, secret)
  end

  local keys: Keys = {
    at = Service.folder({
      README = Service.file({ read = function(): string return README end }),
      ctl = Service.control(listed, takes),
      env = Service.file({ mode = 0x100, read = variables }),
      needkey = Service.file({ mode = 0x100, open = follow }),
    }),
    db = db, missing = missing, readers = readers, changed = changed, env = env, puts = nil, closed = false,
  }
  made_keys[1] = keys
  return keys
end

return Factotum
