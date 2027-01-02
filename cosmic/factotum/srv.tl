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
---   `{"proto":"header","host":"api.openai.com"}`. Each program that has the file open gets each line. The `proto` is `oauth`
---   if the person can sign in there.
--- - `signin`: signs in to a service ([`Factotum.GITHUB`]). Write its host, and read a line with the code that the person
---   enters and the address for it. The next read waits until the person is signed in:
---
---       {"host":"github.com","code":"WDJB-MJHT","url":"https://github.com/login/device"}
---       {"host":"github.com","signed_in":true}
---
--- A key is for one host, and a host has at most one. A sign-in is for all hosts of its service. `ctl` and `signin` refuse a
--- host that has a key or a sign-in, and they delete none: otherwise a program could put its own key in the place of the
--- person's. [`Keys.delete`] is for what the person uses: the command `cosmic keys`, or the app named Keys of use.cosmic.as.
---
--- The code that connects to a host asks for the key with [`Keys.need`], and puts it into the request. The `proto` says how
--- the secret is used: `header` is for one that goes into a header of an HTTP request, such as an API key or a password.
--- `oauth` is a sign-in, which `ctl` lists and does not take. [`Keys.find`] renews its token before it ends. `tailnet` is an
--- auth key, with which a node joins a tailnet without a person. Its host is the control server, and only a node asks for
--- it ([`Keys.auth_key`]).
---
--- The key of the host `claude.ai` is a token for a Claude subscription, which `claude setup-token` prints. Claude Code sends it to
--- `api.anthropic.com`, which can have an API key too. So `key:claude.ai` stands for the token at that host also.
---
--- On a computer, `cosmic machine` runs this service for the person's own keys ([`Factotum.path`]), with the proxy. Its
--- programs have it as the service `keys` at [`Service.MACHINE`]: `mount /dev/machine/keys /mnt/factotum`. With `--name`, the machine has keys of
--- its own instead, and an app gives it a database with `--keys`.
---
--- In a web page whose machine has no keys, [`cosmic.factotum.page`] runs it for the page, which puts the keys into the requests itself
--- ([`Keys.signed`]).
---
--- The keys are in an SQLite database, which only its owner can read. It is encrypted only if [`Factotum.open`] gets a key for it.

local Clock = require("cosmic.clock")
local type Config = require("internal.cosmic.relay_config")
local configuration = require("internal.cosmic.configuration")
local Credential = require("internal.cosmic.relay_credential")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local type MachineKeys = require("internal.cosmic.machine_keys")
local type NetProxy = require("cosmic.net.proxy")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local type Directory = require("cosmic.directory")

local README <const> = [[
factotum holds your API keys and passwords. A program can use a key, but no file here gives the secret back.

  cat ctl       list the keys, without the secrets
  cat env       list the variables that a program needs to use a key, if it does not have them
  cat needkey   wait for keys that are missing, one JSON object on each line
  cat signin    show the last sign-in, and wait until it is complete

To add a key, write a whole line to ctl:

  echo 'key {"proto":"header","host":"api.openai.com","!key":"sk-..."}' > ctl

To sign in to GitHub, write its host to signin. Then enter the code at the address that signin gives:

  echo github.com > signin; cat signin

A host has one key or sign-in. No file here replaces or deletes one.

To join a tailnet without a sign-in, add a reusable auth key for its control server. That of Tailscale is:

  echo 'key {"proto":"tailnet","host":"controlplane.tailscale.com","!key":"tskey-auth-..."}' > ctl

The line up in the ctl of the service tailnet then uses it if the computer or the web page needs to sign in.
So does cosmic tailscale on a computer, but not in a machine with a disk of its own.
Any program that can write up can then join, and no person approves it. key:HOST does not use this key.

To use a key, send key:HOST in place of it, over https, to that host alone:

  curl -H 'Authorization: Bearer key:api.openai.com' https://api.openai.com/v1/models

It can also be in the headers X-Api-Key and X-Goog-Api-Key, or the user or password of a Basic header.
The host is one at port 443, and the key has 16 or more visible ASCII characters and no space.
In a web page, the host can have another port, and the key can be shorter.
On a computer or in an app, a program that cosmic machine started has the variables of env. Start another one with them:

  (set -a; . ./env; curl ...)

A key with the proto "oauth" is a sign-in. The names key:github.com and key:api.github.com both stand for
that of GitHub, at both hosts. It is renewed when it is used. GITHUB_TOKEN is in env after the sign-in.

To have Claude Code use your Claude subscription, run claude setup-token, and add the token that it prints:

  echo 'key {"proto":"header","host":"claude.ai","!key":"sk-ant-oat01-..."}' > ctl

The name key:claude.ai then stands for it at api.anthropic.com too, and CLAUDE_CODE_OAUTH_TOKEN is in env.

In a web page, a program needs no variables, and env is empty. A request that needs a missing key waits
while a program has needkey open. It goes on when the key is added, and fails when the last program
closes needkey. Without a sign-in to GitHub, a GET or HEAD request goes there without the name of the key.
On a computer or in an app, a request that needs a missing key goes to the host as it is, and nothing waits.
]]

--- The schema, one step for each version ([`Sqlite.Handle.migrate`]).
local STEPS <const>: {Sqlite.Migration} = {
  "CREATE TABLE keys (host TEXT PRIMARY KEY, proto TEXT NOT NULL, secret TEXT NOT NULL) STRICT, WITHOUT ROWID;",
  "CREATE TABLE states (name TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT, WITHOUT ROWID;",
}

--- A service that the person signs in to with a code, by OAuth's device flow ([`cosmic.oauth`]).
local record SignsIn
  --- Its name for people.
  name: string
  --- The hosts that take its token. The sign-in is kept for the first.
  hosts: {string}
  --- The address that gives a code.
  code: string
  --- The address that gives a token for the code, and the next token.
  token: string
  --- The id of cosmic's own App at the service, which is not secret.
  client: string
  --- Where the person chooses what the App can reach.
  install: string
  --- The variable in which programs look for the token.
  variable: string
  --- The name that stands for the token in that variable.
  value: string
end

local GITHUB <const>: SignsIn = {
  name = "GitHub", hosts = { "github.com", "api.github.com" },
  code = "https://github.com/login/device/code", token = "https://github.com/login/oauth/access_token",
  client = "Iv23liCPmlDYIj5DvZkK", install = "https://github.com/apps/use-cosmic-as/installations/new",
  variable = "GITHUB_TOKEN", value = "key:api.github.com",
}

local SERVICES <const>: {SignsIn} = { GITHUB }

--- The host whose key is a token for a Claude subscription, where that token is used, and the variable in which Claude Code looks for it.
local CLAUDE <const>, CLAUDE_AT <const>, CLAUDE_VARIABLE <const> = "claude.ai", "api.anthropic.com", "CLAUDE_CODE_OAUTH_TOKEN"

--- Returns the service that `host` belongs to, if the person can sign in there.
local function service_of(host: string): SignsIn?
  for _, service in ipairs(SERVICES) do
    for _, one in ipairs(service.hosts) do
      if one == host then return service end
    end
  end
  return nil
end

--- A sign-in, as the database has it in JSON.
local record Kept
  --- The id of the App that asked for the token.
  client: string
  --- The token.
  token: string
  --- What gives the next token, once.
  refresh?: string
  --- When the token ends, in Unix seconds, if it does.
  ends?: integer
end

local KEPT <const> = Shape.record_of("Kept")

--- How long before its end a token is renewed, and the time between two tries, in seconds.
local EARLY <const>, AGAIN <const> = 300, 60
--- How long a service may take to answer.
local ANSWER_NS <const> = Clock.seconds(20)

local function now_s(): integer
  return Clock.now_ns() // Clock.seconds(1)
end

--- Whether the token of `kept` works for `left` more seconds.
local function lasts(kept: Kept, left: integer): boolean
  local ends = kept.ends
  return ends == nil or ends > now_s() + left
end

--- Returns `tokens`, which the App `client` got, as the database has them. `refresh` is what gives the next token if the
--- service did not say.
local function kept_as(tokens: Oauth.Tokens, client: string, refresh?: string): string
  local seconds = tokens.expires_in_seconds
  local kept: Kept = { client = client, token = tokens.access_token, refresh = tokens.refresh_token or refresh,
    ends = if seconds ~= nil then now_s() + seconds else nil end }
  return assert(Json.encode_any(kept))
end

--- A sign-in that waits for the person, as the database has it in JSON.
local record Waiting
  --- The id of the App that asked for the code.
  client: string
  code: Oauth.DeviceCode
end

local WAITING <const> = Shape.record_of("Waiting")
--- A code is given again only if it lasts so many seconds more.
local LEFT <const> = 120

--- Returns the name of the state with the sign-in to `service` that waits.
local function waiting_name(service: SignsIn): string
  return "sign-in " .. service.hosts[1]!
end

local CLOSED <const> = "the database of the keys is closed"
local FORM <const> = [[key {"proto":"header","host":"HOST","!key":"SECRET"}]]
--- The control server of Tailscale. It has another name, for which this key is used too.
local TAILSCALE <const>, TAILSCALE_TOO <const> = "controlplane.tailscale.com", "login.tailscale.com"

--- Opens the database file `path` with its tables. `key` encrypts it.
local function database(path: string, key?: string): (Sqlite.Handle) | (nil, Failure)
  local db, why = Sqlite.open(path, { writable = true, mode = 0x180, key = key })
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
  return db
end

local function copied(headers: {string: string}): mut {string: string}
  local out: mut {string: string} = {}
  for name, value in pairs(headers) do
    out[name] = value
  end
  return out
end

--- Puts `value` into `headers`, at the places that hold a name of the key for one of `names`, and returns whether there is one.
local function put_in(headers: mut {string: string}, names: {string}, value: string): boolean
  local held: mut {Config.Credential} = {}
  for i, name in ipairs(names) do
    held[i] = { name = name, host = name, given = "key:" .. name, value = value, placeholder = string.rep("\0", math.max(#value, 1)) }
  end
  return #Credential.put_in(headers, held, math.maxinteger).names > 0
end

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

--- Reads the JSON of a line of `ctl`, and returns the host, the secret and the proto. A Failure has no text of the line, because any part
--- of a line that is wrong can be the secret.
local function read_key(text: string): (string, string, string) | (nil, Failure)
  local given, _ = Json.decode_object(text)
  if given == nil then return nil, Failure.new("the key is not a JSON object: write " .. FORM) end
  for name in pairs(given) do
    if name ~= "proto" and name ~= "host" and name ~= "!key" then
      return nil, Failure.new("a key has proto, host and !key, and nothing else: write " .. FORM)
    end
  end
  local host, secret, proto = given["host"], given["!key"], given["proto"]
  if not (proto is string) or (proto ~= "header" and proto ~= "tailnet") then
    return nil, Failure.new('the proto of a key is "header", or "tailnet" for an auth key: write ' .. FORM)
  end
  if not (host is string) then return nil, Failure.new("the key has no host: write " .. FORM) end
  if not (secret is string) or secret == "" then
    return nil, Failure.new("the key has no secret in !key: write " .. FORM)
  end
  local name, unfit = checked(host, secret)
  if name == nil then return nil, unfit end
  return name, secret, proto
end

--- Returns how the person gives the key for `host`.
local function proto_of(host: string): string
  return if service_of(host) ~= nil then "oauth" else "header" end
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
  --- `header`, `oauth` or `tailnet`.
  proto: string
end

--- Returns why `host` gets no other key.
local function there_already(host: string): string
  return host .. " has a key already: it is not replaced"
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
  --- Sends a request to a service in place of [`Http.request`]. A test gives its own.
  request?: Oauth.Request
  --- Held while the database changes, because all tasks share one transaction. Leave it to the functions here.
  turn: Poll.Lock
  --- When to try again to renew a token that still works, in Unix seconds. Leave it to the functions here.
  mut later: integer
  --- The tasks that wait for the person to enter a code. Leave them to the functions here.
  signing: mut {Poll.Task: boolean}
  --- Whether [`close`] was called.
  mut closed: boolean
  --- Whether the database is closed, which comes after all that [`close`] waits for. Leave it to the functions here.
  mut ended: boolean

  --- Runs `work` in a transaction, also if [`close`] waits for it. No other task or process changes a key meanwhile, also if
  --- `work` waits for the network. Leave it to the functions here.
  function stores(self, work: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    local ours, cancelled = self.turn:acquire()
    if ours == nil then return nil, cancelled end
    local _ <close> = Defer.new(function() self.turn:release() end)
    if self.ended then return nil, Failure.new(CLOSED) end
    return self.db:transact(work)
  end

  --- Runs `work` as [`stores`] does, or fails if [`close`] was called. Leave it to the functions here.
  function changes(self, work: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
    return self:stores(function(): (true) | (nil, Failure)
      if self.closed then return nil, Failure.new(CLOSED) end
      return work()
    end)
  end

  --- Returns how to ask a service as the App `client`. Leave it to the functions here.
  function asks(self, client: string): Oauth.PostOptions
    local puts = self.puts
    local way = if puts ~= nil then puts.way else nil end
    local request = self.request
    if request == nil and way ~= nil then
      -- This process can have the variables of its own proxy by now.
      request = function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        return Http.request(method, url, { ...how, roots = "none", ca = way.trust, dial = way.dial })
      end
    end
    -- GitHub has no hybrid key exchange yet.
    return { client_id = client, timeout_ns = ANSWER_NS, classical = true, request = request }
  end

  --- Returns the sign-in to `service`, or false if there is none. One that cannot be read has ended. Leave it to the
  --- functions here.
  function kept(self, service: SignsIn): (Kept | false) | (nil, Failure)
    local row, unread = self.db:one("SELECT secret FROM keys WHERE host = ?1 AND proto = 'oauth'", { service.hosts[1]! })
    if row ~= nil then
      local kept, _ = Shape.decode_into(row:text(1), KEPT.spec)
      return kept or { client = "", token = "", refresh = nil, ends = 0 }
    end
    if unread ~= nil then return nil, unread end
    return false
  end

  --- Returns the host of the key or the sign-in that `host` has, or false if it has none. Leave it to the functions here.
  function taken(self, host: string): (string | false) | (nil, Failure)
    local service = service_of(host)
    local row, unread = self.db:one("SELECT host FROM keys WHERE host = ?1 OR (host = ?2 AND proto = 'oauth')",
      { host, if service ~= nil then service.hosts[1]! else host end })
    if row ~= nil then return row:text(1) end
    if unread ~= nil then return nil, unread end
    return false
  end

  --- Returns true if no host of `service` has a key or a sign-in, or nil and a Failure. Leave it to the functions here.
  function free(self, service: SignsIn): (true) | (nil, Failure)
    for _, one in ipairs(service.hosts) do
      local taken, untold = self:taken(one)
      if taken == nil then return nil, untold end
      if taken ~= false then return nil, Failure.new(there_already(taken)) end
    end
    return true
  end

  --- Renews the sign-in to `service`, and returns a token that works, or false if the sign-in has ended. Leave it to the
  --- functions here.
  function renew(self, service: SignsIn, left: integer): (string | false) | (nil, Failure)
    local got: string | false = false
    local done, undone = self:changes(function(): (true) | (nil, Failure)
      -- Another task or process can have done it meanwhile.
      local kept, unread = self:kept(service)
      if kept == nil then return nil, unread end
      if kept == false then return true end
      if lasts(kept, left) or (now_s() < self.later and lasts(kept, 0)) then
        got = kept.token
        return true
      end
      local refresh = kept.refresh
      local unanswered: Failure? = nil
      if refresh ~= nil then
        local answer, unsent = Oauth.post(service.token, { { name = "grant_type", value = "refresh_token" },
          { name = "refresh_token", value = refresh } }, self:asks(kept.client))
        if answer == nil then
          unanswered = unsent
        else
          local tokens, _ = Oauth.tokens(answer)
          if tokens ~= nil then
            got = tokens.access_token
            local put, unput = self.db:run("UPDATE keys SET secret = ?2 WHERE host = ?1", { service.hosts[1]!, kept_as(tokens, kept.client, refresh) })
            if put == nil then return nil, unput end
            return true
          end
          -- Without what the service says of it, which can quote the token that it got.
          local refused = Oauth.error_of(answer)
          if answer.status >= 500 or answer.status == 429 or refused == nil then
            unanswered = Failure.new("the service returned HTTP " .. tostring(answer.status))
          end
        end
      end
      if lasts(kept, 0) then
        self.later, got = now_s() + AGAIN, kept.token
        return true
      end
      if unanswered ~= nil then
        return nil, Failure.within(unanswered, "the sign-in to " .. service.name .. " is not renewed")
      end
      local gone, still = self.db:run("DELETE FROM keys WHERE host = ?1", { service.hosts[1]! })
      if gone == nil then return nil, still end
      self.changed:notify_all()
      return true
    end)
    if done == nil then return nil, undone end
    return got
  end

  --- Starts a sign-in to the service of `host`, and returns the code that the person enters at its address. Then call
  --- [`finish_sign_in`]. If an earlier sign-in still waits, this returns its code: a page can end while the person is at the
  --- service. `client` is the id of an App in place of cosmic's own. Returns nil and a Failure if the person cannot
  --- sign in there, if one of the service's hosts has a key or a sign-in, or if the service gives no code.
  function start_sign_in(self, host: string, client?: string): (Oauth.DeviceCode) | (nil, Failure)
    local name, unnamed = name_of(host)
    if name == nil then return nil, unnamed end
    local service = service_of(name)
    if service == nil then
      return nil, Failure.new("a sign-in is for github.com: write a key for " .. name .. " to the file ctl")
    end
    if self.closed then return nil, Failure.new(CLOSED) end
    -- One that has ended goes.
    local there, unread = self:find(service.hosts[1]!)
    if there == nil then return nil, unread end
    if self.closed then return nil, Failure.new(CLOSED) end
    local free, unfree = self:free(service)
    if free == nil then return nil, unfree end
    local app = client or service.client
    local before, unkept = self:state(waiting_name(service))
    if before == nil then return nil, unkept end
    local waiting = if before ~= false then Shape.decode_into(before, WAITING.spec) else nil end
    if waiting ~= nil and waiting.client == app and waiting.code.expires_at > now_s() + LEFT then
      return waiting.code
    end
    local code, uncoded = Oauth.device_code(service.code, {}, self:asks(app))
    if code == nil then return nil, uncoded end
    local next_one: Waiting = { client = app, code = code }
    local stored, unstored = self:keep(waiting_name(service), assert(Json.encode_any(next_one)))
    if stored == nil then return nil, unstored end
    -- Nobody would end a wait for the person that starts now.
    if self.closed then return nil, Failure.new(CLOSED) end
    return code
  end

  --- Waits until the person has entered `code`, which [`start_sign_in`] gave for the same `host` and `client`, and keeps the
  --- sign-in. Returns nil and a Failure as [`Oauth.device_tokens`] does, or if a host of the service got a key meanwhile.
  function finish_sign_in(self, host: string, code: Oauth.DeviceCode, client?: string): (true) | (nil, Failure)
    local service = assert(service_of(assert(name_of(host))))
    local app = client or service.client
    -- A code gives a token once, so a cancel ends the wait only between two requests, and not before the token is kept.
    local how = self:asks(app)
    local send: Oauth.Request = how.request or Http.request
    local tokens, why = Oauth.device_tokens(service.token, code, { ...how, request = function(method: string, url: string, its: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      local replies: mut {Http.Reply} = {}
      local unsent = Failure.new(CLOSED)
      Poll.shielded(function()
        local got, lost = send(method, url, its)
        if got == nil then unsent = lost else replies[1] = got end
      end)
      if #replies == 0 then return nil, unsent end
      return replies[1]!
    end })
    if tokens == nil then
      if why.kind == "cancelled" or self.closed then return nil, why end
      -- The code gives no token any more. Another process can have had it.
      local _, _ = self:keep(waiting_name(service))
      local kept, _ = self:kept(service)
      if kept ~= nil and kept ~= false then
        self.changed:notify_all()
        return true
      end
      return nil, why
    end
    local undone: mut {Failure} = {}
    local function kept(): (true) | (nil, Failure)
      local free, unfree = self:free(service)
      if free == nil then return nil, unfree end
      local put, unput = self.db:run("INSERT INTO keys (host, proto, secret) VALUES (?1, 'oauth', ?2)", { service.hosts[1]!, kept_as(tokens, app) })
      if put == nil then return nil, unput end
      local gone, still = self.db:run("DELETE FROM states WHERE name = ?1", { waiting_name(service) })
      if gone == nil then return nil, still end
      return true
    end
    Poll.shielded(function()
      local done, failed = self:stores(kept)
      if done == nil then undone[1] = failed end
    end)
    self.changed:notify_all()
    if #undone > 0 then return nil, undone[1]! end
    return true
  end

  --- Returns the hosts that have a key, in order. Returns nil and a Failure if the database fails.
  function hosts(self): ({Held}) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    return self.db:map("SELECT host, proto FROM keys ORDER BY host", nil, function(row: Sqlite.Row): Held
      return { host = row:text(1), proto = row:text(2) }
    end)
  end

  --- Adds `secret` as the key for `host`, as a line of `ctl` does. `proto` is `header` or `tailnet`. If nil, it is
  --- `tailnet` for Tailscale's control server and `header` for any other host. Returns nil and a Failure if the host has a
  --- key, if no key can be for it, or if the database fails.
  function add(self, host: string, secret: string, proto?: string): (true) | (nil, Failure)
    local name, unfit = checked(host, secret)
    if name == nil then return nil, unfit end
    if secret == "" then return nil, Failure.new("the secret is empty") end
    local used = proto or (if name == TAILSCALE or name == TAILSCALE_TOO then "tailnet" else "header" end)
    if used == "tailnet" and name == TAILSCALE_TOO then name = TAILSCALE end
    local done, undone = self:changes(function(): (true) | (nil, Failure)
      local taken, unread = self:taken(name)
      if taken == nil then return nil, unread end
      if taken ~= false then return nil, Failure.new(there_already(taken)) end
      local added, unadded = self.db:run("INSERT INTO keys (host, proto, secret) VALUES (?1, ?2, ?3)", { name, used, secret })
      if added == nil then return nil, unadded end
      return true
    end)
    -- A request can wait for a key that another process added.
    self.changed:notify_all()
    if done == nil then return nil, undone end
    return true
  end

  --- Returns the secret for `host`, a name with a port if that is not 443, or false if there is none. For a sign-in
  --- that is the token, which is renewed first if it ends within `left` seconds (5 minutes if nil). A renewal ends the token
  --- that was there. If the service refuses it, the sign-in goes when its token ends. Returns nil and a Failure if the
  --- database fails, or if the token has ended and the service does not answer.
  function find(self, host: string, left?: integer): (string | false) | (nil, Failure)
    local name, unnamed = name_of(host)
    if name == nil then return nil, unnamed end
    if self.closed then return nil, Failure.new(CLOSED) end
    local row, unread = self.db:one("SELECT secret FROM keys WHERE host = ?1 AND proto = 'header'", { name })
    if row ~= nil then return row:text(1) end
    if unread ~= nil then return nil, unread end
    local service = service_of(name)
    if service == nil then return false end
    local kept, unkept = self:kept(service)
    if kept == nil then return nil, unkept end
    if kept == false then return false end
    local early = left or EARLY
    if lasts(kept, early) then return kept.token end
    -- In a task of its own, because what gives the next token works once: the caller can be killed while the service answers.
    local got, why: string | false, Failure? = false, nil
    local renewal = Poll.spawn(function()
      local token, unrenewed = self:renew(service, early)
      if token == nil then why = unrenewed else got = token end
    end)
    local joined, cancelled = renewal:join()
    if joined == nil then return nil, cancelled end
    local trouble = why
    if trouble ~= nil then return nil, trouble end
    return got
  end

  --- Returns the auth key with which a node joins at the control server `server`, such as `https://controlplane.tailscale.com`,
  --- or false if there is none. The key goes only to the host that it is for, so there is none for a server without https.
  --- Returns nil and a Failure if the database fails.
  function auth_key(self, server: string): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    local host = server:match("^[Hh][Tt][Tt][Pp][Ss]://([^/]+)/*$")
    local name = if host ~= nil then name_of(host) else nil end
    if name == nil then return false end
    local row, unread = self.db:one("SELECT secret FROM keys WHERE host = ?1 AND proto = 'tailnet'",
      { if name == TAILSCALE_TOO then TAILSCALE else name end })
    if row ~= nil then return row:text(1) end
    if unread ~= nil then return nil, unread end
    return false
  end

  --- Returns the variables of the services that the person is signed in to, and of a Claude subscription, with the names that stand for the tokens.
  --- Returns nil and a Failure if the database fails.
  function tokens(self): ({string: string}) | (nil, Failure)
    local out: mut {string: string} = {}
    if self.closed then return nil, Failure.new(CLOSED) end
    for _, service in ipairs(SERVICES) do
      local kept, unread = self:kept(service)
      if kept == nil then return nil, unread end
      if kept ~= false then out[service.variable] = service.value end
    end
    local claude, unread = self:find(CLAUDE)
    if claude == nil then return nil, unread end
    if claude ~= false then out[CLAUDE_VARIABLE] = "key:" .. CLAUDE end
    return out
  end

  --- Returns what a proxy puts into a request to `host`: the key for it ([`find`]), and at `api.anthropic.com` also the token for a Claude
  --- subscription. The list is empty if there is none. Returns nil and a Failure if the database fails.
  function found(self, host: string): ({MachineKeys.Found}) | (nil, Failure)
    local out: mut {MachineKeys.Found} = {}
    for _, name in ipairs(if host == CLAUDE_AT then { host, CLAUDE } else { host } end) do
      local one, why = self:found_for(name)
      if one == nil then return nil, why end
      if one ~= false then out[#out + 1] = one end
    end
    return out
  end

  --- Returns the key for `host` with the names that stand for it, or false if the host has none. At each host of a service,
  --- the names of all its hosts stand for the token. Returns nil and a Failure if the database fails. Leave it to the functions here.
  function found_for(self, host: string): (MachineKeys.Found | false) | (nil, Failure)
    local value, why = self:find(host)
    if value == false then return false end
    if self.closed then return nil, Failure.new(CLOSED) end
    local names: {string}? = nil
    local service = service_of(host)
    if service ~= nil then
      local kept, unread = self:kept(service)
      if kept == nil then return nil, unread end
      if kept ~= false then names = service.hosts end
    end
    if value ~= nil then return { value = value, names = names or { host }, unfit = nil } end
    if names == nil then return nil, why end
    -- The request gets the reason, and not the refusal that GitHub has for a name.
    return { value = "", names = names, unfit = "out of reach: " .. why.message }
  end

  --- Starts a proxy on this computer's loopback that puts the keys into the requests of programs, and returns the variables
  --- that a program needs to use it. A program sends `key:HOST` in place of the key, over https, in an
  --- `Authorization`, `X-Api-Key` or `X-Goog-Api-Key` header: as the whole value, after a scheme (`Bearer`), or as the user or
  --- password of a `Basic` header (for a password, the user is at most 16 bytes). A reply that shows the key has `*` for each
  --- byte of it. A request to a host with a key is made again here: it is HTTP/1.1, with no WebSocket and no part of a body (a
  --- range), and a compressed reply is refused. A key that is added or deleted counts from the next connection on. The variables have a password, because
  --- each user of this computer can connect to the proxy. [`close`] ends it. A second call returns the same variables.
  --- Returns nil and a Failure if the proxy cannot start. `network` is as in [`MachineKeys.open`]: the connections go to the hosts of a
  --- network that this program is in by itself.
  function proxy(self, network?: NetProxy.Dial): ({string: string}) | (nil, Failure)
    if self.puts ~= nil then return self.env end
    if self.closed then return nil, Failure.new(CLOSED) end
    local made, unmade = require("internal.cosmic.machine_keys").open(function(host: string): ({MachineKeys.Found}) | (nil, Failure)
      return self:found(host)
    end, network)
    if made == nil then return nil, unmade end
    self.puts = made
    for name, value in pairs(made.env) do
      self.env[name] = value
    end
    return self.env
  end

  --- Returns the secret for `host`, a name with a port if that is not 443. If there is none, it waits until `ctl` takes one,
  --- while a program has `needkey` open. Returns nil and a Failure if no program has it open, if the last one closes it, if
  --- [`find`] does, or if the wait is cancelled. The wait does not see a key that another process adds. For a sign-in, it
  --- returns the token.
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
        return nil, Failure.new("there is no key for " .. name .. ": write " .. (if service_of(name) ~= nil then
          name .. " to the file signin, or " else "" end) .. "a line such as " .. FORM .. " to the file ctl, of factotum")
      end
      if mine == nil then
        local there = self.missing[name]
        if there == nil then
          there = { waits = 0, refused = false }
          self.missing[name] = there
          for log in pairs(self.readers) do
            log:append(shown(name, proto_of(name)) .. "}\n")
          end
        end
        there.waits = there.waits + 1
        waiting = there
      end
      local woken, why = self.changed:wait()
      if woken == nil then return nil, why end
    end
  end

  --- Deletes the key for `host` or the sign-in to its service, and returns whether there was one. Nothing of it
  --- stays in the database file. A program can then add another.
  function delete(self, host: string): (boolean) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    local name, unnamed = name_of(host)
    if name == nil then return nil, unnamed end
    local service = service_of(name)
    local was = false
    local done, undone = self:changes(function(): (true) | (nil, Failure)
      local gone, why = self.db:run("DELETE FROM keys WHERE host = ?1 OR (host = ?2 AND proto = 'oauth')",
        { name, if service ~= nil then service.hosts[1]! else name end })
      if gone == nil then return nil, why end
      was = self.db:changes() > 0
      return true
    end)
    self.changed:notify_all()
    if done == nil then return nil, undone end
    return was
  end

  --- Returns `headers`, of a request to `host` with the method `method`, with the key in place of its name. This is for a
  --- program that makes the requests of others itself, such as a web page. The names of `headers` are in lower case. If there
  --- is no key, it waits as [`need`] does. But if the key is a sign-in, a GET or HEAD request gets no key and loses its
  --- name, because anyone can read what is public. A host that can have no key gets `headers` as they are. Returns nil and a Failure if [`need`] does, or if no header can carry the key.
  function signed(self, host: string, method: string, headers: {string: string}): ({string: string}) | (nil, Failure)
    local name, _ = name_of(host)
    if name == nil then return headers end
    if name ~= CLAUDE_AT then return self:signed_by(name, method, headers) end
    local out, unsigned = self:signed_by(CLAUDE, method, headers)
    if out == nil then return nil, unsigned end
    return self:signed_by(name, method, out)
  end

  --- Returns `headers` as [`signed`] does, with the key for `name` alone. Leave it to the functions here.
  function signed_by(self, name: string, method: string, headers: {string: string}): ({string: string}) | (nil, Failure)
    local service = service_of(name)
    local all: {string} = if service ~= nil then service.hosts else { name } end
    local bare = copied(headers)
    if not put_in(bare, all, "") then return headers end
    while true do
      local found, why = self:found_for(name)
      if found == nil then return nil, why end
      if found ~= false then
        local unfit = found.unfit or (if found.value:find("[^!-~]") ~= nil then "not of visible ASCII alone, as a header carries it" else nil end)
        if unfit ~= nil then return nil, Failure.new("the key for " .. name .. " is " .. unfit) end
        local out = copied(headers)
        local _ = put_in(out, found.names, found.value)
        return out
      end
      if service ~= nil and (method == "GET" or method == "HEAD") then
        local out: mut {string: string} = {}
        for header, value in pairs(headers) do
          if bare[header] == value then out[header] = value end
        end
        return out
      end
      local secret, unmet = self:need(name)
      if secret == nil then return nil, unmet end
    end
  end

  --- Returns the state `name` that [`keep`] kept, or false if there is none. Returns nil and a Failure if the database fails.
  function state(self, name: string): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new(CLOSED) end
    local row, unread = self.db:one("SELECT value FROM states WHERE name = ?1", { name })
    if row ~= nil then return row:text(1) end
    if unread ~= nil then return nil, unread end
    return false
  end

  --- Keeps `value` as the state `name`, or with nil deletes it. This is for a part of the system that has secrets of its own, such
  --- as the node of a tailnet. No file shows a state.
  function keep(self, name: string, value?: string): (true) | (nil, Failure)
    return self:changes(function(): (true) | (nil, Failure)
      local gone, still = self.db:run("DELETE FROM states WHERE name = ?1", { name })
      if gone == nil then return nil, still end
      if value == nil then return true end
      local kept, unkept = self.db:run("INSERT INTO states (name, value) VALUES (?1, ?2)", { name, value })
      if kept == nil then return nil, unkept end
      return true
    end)
  end

  --- Copies all keys and states to the new database file `path`. `key` encrypts that, as in [`Factotum.open`]. Returns nil and
  --- a Failure if one of the two databases fails, or if `path` has one of the keys already.
  function copy(self, path: string, key?: string): (true) | (nil, Failure)
    return self:changes(function(): (true) | (nil, Failure)
      local to, unopened = database(path, key)
      if to == nil then return nil, unopened end
      local done, undone = to:transact(function(): (true) | (nil, Failure)
        local keys, unread = self.db:rows("SELECT host, proto, secret FROM keys")
        if keys == nil then return nil, unread end
        for _, row in ipairs(keys) do
          local added, unadded = to:run("INSERT INTO keys (host, proto, secret) VALUES (?1, ?2, ?3)", { row:text(1), row:text(2), row:text(3) })
          if added == nil then return nil, unadded end
        end
        local states, lost = self.db:rows("SELECT name, value FROM states")
        if states == nil then return nil, lost end
        for _, row in ipairs(states) do
          local added, unadded = to:run("INSERT INTO states (name, value) VALUES (?1, ?2)", { row:text(1), row:text(2) })
          if added == nil then return nil, unadded end
        end
        return true
      end)
      local closed, unclosed = to:close()
      if done == nil then return nil, undone end
      if closed == nil then return nil, unclosed end
      return true
    end)
  end

  --- Ends the proxy and closes the database. Each request that waits fails, and so does each later use of a key. It waits
  --- for a renewal or the last step of a sign-in that is under way, because what gives the token works once. A second close does nothing.
  function close(self): (true) | (nil, Failure)
    self.closed = true
    refuse(self.missing, self.changed)
    local signing: mut {Poll.Task} = {}
    for task in pairs(self.signing) do
      task:cancel()
      signing[#signing + 1] = task
    end
    -- It cannot wait in a task that is killed.
    local _, _ = pcall(Poll.shielded, function()
      for _, task in ipairs(signing) do
        local _, _ = task:join()
      end
      if self.turn:acquire() ~= nil then self.turn:release() end
    end)
    local puts = self.puts
    self.puts = nil
    if puts ~= nil then puts:close() end
    self.ended = true
    return self.db:close()
  end
end

local record Factotum
  --- Returns `host` as [`Keys.hosts`] has it: in lower case, and with a port only if that is not 443. Returns nil and a
  --- Failure if no key can be for it.
  name_of: function(host: string): (string) | (nil, Failure)
  --- The keys, as [`Factotum.open`] gives them.
  type Keys = Keys
  --- How [`Factotum.open`] opens the keys.
  record Options
    --- 32 random bytes that encrypt the database, as in [`Sqlite.open`]; nil for one that is not encrypted.
    key?: string
    --- Sends the requests to a service in place of [`Http.request`]. A test gives its own.
    request?: Oauth.Request
  end
  --- A service that the person signs in to.
  type Service = SignsIn
  --- A sign-in, as the database has it.
  type Kept = Kept
  --- The sign-in to GitHub, by cosmic's own App. That may read and write contents and pull requests where it is installed.
  GITHUB: SignsIn
  --- The host `claude.ai`, whose key is a token for a Claude subscription ([`cosmic.factotum.srv`]).
  CLAUDE: string
  --- The variable in which Claude Code looks for that token.
  CLAUDE_VARIABLE: string
  --- The host of Tailscale's control server. Its key is an auth key, with the proto `tailnet`.
  TAILSCALE: string
  --- A host that has a key, as [`Keys.hosts`] gives it.
  type Held = Held
  --- A host whose key is missing, in [`Keys.missing`].
  type Missing = Missing
end

Factotum.name_of = name_of
Factotum.GITHUB = GITHUB
Factotum.CLAUDE = CLAUDE
Factotum.CLAUDE_VARIABLE = CLAUDE_VARIABLE
Factotum.TAILSCALE = TAILSCALE

--- Returns the path of the person's own keys, `cosmic/keys.db` in the configuration directory that `env` names, or nil if it
--- names no home directory.
function Factotum.path(env: function(string): string?): string?
  return configuration.path(env, "keys.db")
end

--- Returns what [`Keys.auth_key`] has for `server` in the database file `path`, which need not exist. Runs in a task of
--- [`Poll.run`].
function Factotum.auth_key(path: string, server: string): (string | false) | (nil, Failure)
  local status, unread = Fs.status(path)
  if status == nil then return nil, unread end
  if not status.exists then return false end
  local keys, why = Factotum.open(path)
  if keys == nil then return nil, why end
  local _ <close> = Defer.new(function() local _, _ = keys:close() end)
  return keys:auth_key(server)
end

--- Opens the keys in the database file `path`, in a task of [`Poll.run`]. Makes the file and its folder if they are missing.
--- Returns nil and a Failure if the database cannot be opened, or if its schema cannot be brought up to date.
function Factotum.open(path: string, options?: Factotum.Options): (Factotum.Keys) | (nil, Failure)
  local how: Factotum.Options = options or {}
  local made, unmade = Fs.mkdirs(Fs.dirname(path), 0x1c0)
  if made == nil then return nil, unmade end
  local db, why = database(path, how.key)
  if db == nil then return nil, why end

  local missing: mut {string: Missing} = {}
  local readers: mut {Service.Log: boolean} = {}
  local changed = Poll.notifier()

  local function follow(_: Directory.How): Directory.Open
    -- Each reader has the lines from its first on, so a read that was cancelled can be made again.
    local log = Service.log()
    for host in pairs(missing) do
      log:append(shown(host, proto_of(host)) .. "}\n")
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
  -- The files belong to the keys, and use them.
  local made_keys: mut {Keys} = {}
  local function variables(): (string) | (nil, Failure)
    local lines: mut {string} = {}
    if next(env) == nil then return "" end
    local tokens, unread = made_keys[1]!:tokens()
    if tokens == nil then return nil, unread end
    for name, value in pairs(tokens) do
      lines[#lines + 1] = name .. "='" .. value .. "'\n"
    end
    for name, value in pairs(env) do
      lines[#lines + 1] = name .. "='" .. value:gsub("'", "'\\''") .. "'\n"
    end
    table.sort(lines)
    return table.concat(lines)
  end

  local function listed(): string
    local hosts, unread = made_keys[1]!:hosts()
    if hosts == nil then error(unread.message, 0) end
    local lines: mut {string} = {}
    for i, one in ipairs(hosts) do
      lines[i] = "key " .. shown(one.host, one.proto) .. ',"!key":null}\n'
    end
    return table.concat(lines)
  end

  local function add(text: string): (true) | (nil, Failure)
    local host, secret, proto = read_key(text)
    if host == nil then return nil, secret end
    return made_keys[1]!:add(host, secret, proto)
  end

  local last: Service.Log? = nil
  local signing: mut {Poll.Task: boolean} = {}
  local function signs_in(text: string): (Service.Log) | (nil, Failure)
    local host, own = String.trim(text), made_keys[1]!
    local code, uncoded = own:start_sign_in(host)
    if code == nil then return nil, uncoded end
    -- The newest code counts.
    for task in pairs(signing) do
      task:cancel()
    end
    local log = Service.log()
    last = log
    local name = Json.quote(assert(service_of(assert(name_of(host)))).hosts[1]!)
    log:append(('{"host":%s,"code":%s,"url":%s}\n'):format(name, Json.quote(code.user_code), Json.quote(code.verification_uri)))
    local mine: mut {Poll.Task} = {}
    mine[1] = Poll.spawn(function()
      local done, undone = own:finish_sign_in(host, code)
      signing[mine[1]!] = nil
      if done ~= nil then
        log:append('{"host":' .. name .. ',"signed_in":true}\n')
        log:finish()
      elseif undone.kind == "cancelled" then
        log:finish(Failure.new(if own.closed then CLOSED else "a newer sign-in took the place of this one" end))
      else
        log:finish(undone)
      end
    end)
    signing[mine[1]!] = true
    return log
  end

  local keys: Keys = {
    at = Service.folder({
      README = Service.file({ read = function(): string return README end }),
      ctl = Service.control(listed, { key = add }),
      env = Service.file({ mode = 0x100, read = variables }),
      needkey = Service.file({ mode = 0x100, open = follow }),
      signin = Service.exchange(signs_in, function(): Service.Log? return last end),
    }),
    db = db, missing = missing, readers = readers, changed = changed, env = env, puts = nil,
    request = how.request, turn = Poll.lock("factotum: outside a task"), later = 0, signing = signing, closed = false, ended = false,
  }
  made_keys[1] = keys
  return keys
end

return Factotum
