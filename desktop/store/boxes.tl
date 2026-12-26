--- Keeps desktops that their owners sealed: boxes of numbered contents, each with a public key for its name.
---
--- It can open none of what it holds. Who has a box's private key may read, write and delete it, and no one else learns that it is
--- there. `desk` boxes hold a desktop; `door` boxes hold, sealed by a passkey, the key of one. To make a box takes an invite. The desk that
--- the first invite made is the owner's: its key makes the other invites, sees how much each holds, and ends them.
---
---     POST   /1/KEY              {"invite", "kind"}: makes the box
---     GET    /1/KEY              the number, time and pieces of what it holds now, and of what it held before
---     PUT    /1/KEY/piece/HASH   takes a piece, named by its SHA-256
---     GET    /1/KEY/piece/HASH
---     PUT    /1/KEY/NUMBER       {"pieces": [HASH]}: these are now what it holds, where NUMBER is the next one
---     DELETE /1/KEY              forgets all of it, and KEY makes no other box
---
--- For the owner's KEY alone:
---
---     PUT    /1/KEY/invite/NAME  {"hash"}: an invite by that name, whose code has that SHA-256; it takes the place of one that holds nothing
---     GET    /1/KEY/invite/NAME  what came of it
---     DELETE /1/KEY/invite/NAME  ends it, with the boxes that it made
---     GET    /1/KEY/invites      the first of them by name, and with /NAME those after it
---     PUT    /1/KEY/feedback     {"key"}: what seals feedback to the owner, whose secret half this never sees
---     GET    /1/KEY/feedback/NUMBER   one, as it was sealed
---     PUT    /1/KEY/feedback/NUMBER   {"name"}: says yes to the one who asks for an invite there
---     DELETE /1/KEY/feedback/NUMBER
---
--- For every desk:
---
---     GET    /1/KEY/feedback     to the owner, what waits; to others, the key to seal it with
---     POST   /1/KEY/feedback     what that key sealed
---
--- For a KEY of anyone, who asks for an invite:
---
---     POST   /1/KEY/ask          the hash of a code that the asker made, 64 letters of hex, and what the owner's key sealed: one waits with the feedback
---     GET    /1/KEY/ask          that key, and whether the owner said `yes`: the code is an invite then
---
--- Every request says `Authorization: Cosmic TIME HASH SIGNATURE`: milliseconds since 1970, the SHA-256 of the body, and the Ed25519
--- signature by KEY of the text that [`signed`] makes. All but the time is in hex.
---
--- One thread answers all requests, and a handler waits for nothing once it has the body. So what it checks and what it then writes are never
--- apart.
--- @tree

local Attempts = require("cosmic.web.attempts")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Cors = require("cosmic.web.cors")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Web = require("cosmic.web")

local record Boxes
  --- What an invite may have: so many desks and doors at a time, and the most bytes that a desk of it holds.
  record Room
    desk: integer
    door: integer
    bytes: integer
  end
  --- How much there is of what.
  record Limits
    owner: Boxes.Room
    guest: Boxes.Room
    --- How long an invite may make a desk, in milliseconds, and how many are told at once.
    unused_ms: integer
    page: integer
    --- How much feedback an invite may send in a day, and how much waits for the owner at most.
    said_day: integer
    said_most: integer
    --- How often one network asks for an invite in a day, how many wait at most, and how long one waits.
    asked_day: integer
    asked_most: integer
    asked_ms: integer
    --- The writes that a box may take in a day, by its kind.
    writes: {string: integer}
    --- The requests that one network may send in a minute.
    minute: integer
  end
  --- What a store is made of.
  record Spec
    --- The directory of its files.
    dir: string
    --- The SHA-256 of the first invite's code, which is the owner's.
    owner: string
    --- What a test gives in place of [`Boxes.LIMITS`] and of the clock, in milliseconds since 1970.
    limits?: Boxes.Limits
    now?: function(): integer
  end
  --- What there is, unless a test says otherwise.
  LIMITS: Boxes.Limits
end

local DAY_MS <const> = 86400000
--- How far the clock of a device may be off.
local SKEW_MS <const> = 300000
--- The most bytes of a piece, of any other body, and of all pieces of a door.
local PIECE_MOST <const>, ASK_MOST <const>, DOOR_MOST <const> = 1 << 20, 64 << 10, 4096
--- The most pieces in one content.
local PIECES_MOST <const> = 512
--- A box may take in so many times its size in a day.
local DAY_TIMES <const> = 16
--- The most boxes that an invite makes in all, those that are gone among them.
local MADE_MOST <const> = 100
--- How large the words of one who asks for an invite are at most.
local ASKED_SIZE <const> = 16 << 10
--- How often what waits for a time of its own is looked at, where requests come.
local TIDY_MS <const> = 3600000
--- The bodies that a box, or a network with none, may have on their way at a time, and all networks with none together.
local COMING_MOST <const>, STRANGERS_MOST <const> = 16, 64
--- The letters of a key that seals feedback.
local HEARS <const> = 2368
local NOBODY <const> = "the store has no owner now who could read it: try again another day"

Boxes.LIMITS = {
  owner = { desk = 1, door = 40, bytes = 200000000 }, guest = { desk = 1, door = 8, bytes = 50000000 },
  unused_ms = 7 * DAY_MS, page = 100, said_day = 10, said_most = 200, asked_day = 3, asked_most = 50, asked_ms = 30 * DAY_MS,
  writes = { desk = 6000, door = 100 }, minute = 600,
}

--- `box.gone` is 1 once it is deleted: that it was there stays, so that a device that had it hears so. `box.invite` is the hash of the code that
--- made it, or "" once that is ended. `size` is that of all pieces; `day` is the last one in which something was written, `writes` times and
--- `taken` bytes. The bytes of a piece are a file of [`Store.file`]. `invite.until` is when it stops to make a desk.
local SCHEMA <const> = Sqlite.schema([[
  CREATE TABLE box (key TEXT PRIMARY KEY, kind TEXT NOT NULL, invite TEXT NOT NULL, most INTEGER NOT NULL, gone INTEGER NOT NULL DEFAULT 0,
    size INTEGER NOT NULL DEFAULT 0, day INTEGER NOT NULL DEFAULT 0, writes INTEGER NOT NULL DEFAULT 0, taken INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;
  CREATE INDEX box_by_invite ON box (invite, kind, gone);
  CREATE TABLE piece (box TEXT, hash TEXT, at INTEGER NOT NULL, size INTEGER NOT NULL, PRIMARY KEY (box, hash)) WITHOUT ROWID;
  CREATE TABLE held (box TEXT, number INTEGER, at INTEGER NOT NULL, size INTEGER NOT NULL, pieces TEXT NOT NULL, PRIMARY KEY (box, number)) WITHOUT ROWID;
  CREATE TABLE invite (name TEXT PRIMARY KEY, hash TEXT NOT NULL UNIQUE, until INTEGER NOT NULL) WITHOUT ROWID;
  CREATE TABLE owner (key TEXT NOT NULL);
  CREATE TABLE sent (invite TEXT NOT NULL, at INTEGER NOT NULL);
  CREATE TABLE feedback (number INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, at INTEGER NOT NULL, size INTEGER NOT NULL, body BLOB NOT NULL);
  CREATE TABLE ask (number INTEGER PRIMARY KEY, key TEXT NOT NULL UNIQUE, hash TEXT NOT NULL, network TEXT NOT NULL, at INTEGER NOT NULL);
]])

--- A box, as its row has it.
local record Box
  key: string
  kind: string
  invite: string
  most: integer
  gone: boolean
  size: integer
  day: integer
  writes: integer
  taken: integer
end

--- What a box holds, or held before.
local record Held
  number: integer
  at: integer
  size: integer
  pieces: {string}
end

--- A request that its key signed.
local record Asked
  req: Web.Request
  key: string
  body: string
end

local type More = {string: Json.Value}

local function say(status: integer, value: More): Web.Response
  return Web.json(value, { status = status })
end

--- Why not, in words, with what a program reads of that.
local function refuse(status: integer, why: string, more?: More): Web.Response
  local said: mut {string: Json.Value} = { why = why }
  for name, value in pairs(more or {}) do
    said[name] = value
  end
  return say(status, said)
end

local function bytes(body: string): Web.Response
  return { status = 200, headers = { ["Content-Type"] = "application/octet-stream" }, body = body }
end

--- Whether `text` is `length` letters of hex, as this writes them.
local function is_hex(text: string?, length: integer): boolean
  return text ~= nil and #text == length and text:match("^[0-9a-f]+$") ~= nil
end

--- The number that `text` is, from 1, or nil.
local function number_of(text: string): integer?
  return if #text <= 15 and text:match("^[1-9][0-9]*$") ~= nil then math.tointeger(tonumber(text)) else nil end
end

--- Whether an invite may have that name.
local function is_name(text: string?): boolean
  return text ~= nil and #text <= 40 and text:match("^[a-z0-9][a-z0-9-]*$") ~= nil
end

--- What a request signs. The host is in it, so that no other server can use it here.
local function signed(host: string, method: string, path: string, time: string, hash: string): string
  return table.concat({ "cosmic store 1", host, method, path, time, hash, "" }, "\n")
end

--- The network of an address: of IPv6, what a provider gives one customer at most.
local function network_of(host: string): string
  if host:find(":", 1, true) == nil then return host end
  local first = host:match("^(.-)::")
  local parts = String.split(first or host, ":")
  return table.concat({ parts[1] or "", parts[2] or "0", parts[3] or "0" }, ":")
end

local class Store
  db: Sqlite.Handle
  dir: string
  owner: string
  limits: Boxes.Limits
  now: function(): integer
  --- When what waits for a time of its own was looked at last.
  mut tidied: integer
  --- The files whose rows go with the request that is answered now.
  mut going: mut {string}

  function run(self, sql: string, ...: Sqlite.Param)
    assert(self.db:run(sql, { ... }))
  end
  function rows(self, sql: string, ...: Sqlite.Param): {Sqlite.Row}
    return (assert(self.db:rows(sql, { ... })))
  end
  --- The one integer that `sql` gives.
  function count(self, sql: string, ...: Sqlite.Param): integer
    return self:rows(sql, ...)[1]!:integer(1)
  end
  --- Has all that `work` writes be there, or none of it, and then removes the files that are to go: its answer.
  function whole(self, work: function(): Web.Response): Web.Response
    self.going = {}
    local out: Web.Response? = nil
    assert(self.db:transact(function(): (true) | (nil, Failure)
      out = work()
      return true
    end))
    -- One that is cut off here goes at the next start.
    for _, file in ipairs(self.going) do
      assert(Fs.remove(file))
    end
    return assert(out)
  end

  --- Where the bytes of a piece are.
  function file(self, box: string, hash: string): string
    return self.dir .. "/pieces/" .. box .. "-" .. hash
  end

  function box(self, key: string): Box?
    local row = self:rows("SELECT kind, invite, most, gone, size, day, writes, taken FROM box WHERE key = ?1", key)[1]
    if row == nil then return nil end
    return { key = key, kind = row:text(1), invite = row:text(2), most = row:integer(3), gone = row:integer(4) == 1, size = row:integer(5),
      day = row:integer(6), writes = row:integer(7), taken = row:integer(8) }
  end
  --- What it holds now, and before that, newest first.
  function held(self, key: string): {Held}
    local out: mut {Held} = {}
    for i, row in ipairs(self:rows("SELECT number, at, size, pieces FROM held WHERE box = ?1 ORDER BY number DESC", key)) do
      out[i] = { number = row:integer(1), at = row:integer(2), size = row:integer(3), pieces = String.split(row:text(4), " ") }
    end
    return out
  end
  --- Whether it is the owner's desk.
  function owns(self, box: Box?): boolean
    return box ~= nil and not box.gone and box.kind == "desk" and box.invite == self.owner
  end

  --- Drops the pieces of `key` that no content has and that came before `past`.
  function clean(self, key: string, past: integer)
    local size = 0
    for _, row in ipairs(self:rows("DELETE FROM piece WHERE box = ?1 AND at < ?2 AND NOT EXISTS (SELECT 1 FROM held WHERE held.box = ?1 AND instr(held.pieces, piece.hash)) RETURNING hash, size", key, past)) do
      local file = self:file(key, row:text(1))
      self.going[#self.going + 1] = file
      size = size + row:integer(2)
    end
    if size > 0 then self:run("UPDATE box SET size = size - ?2 WHERE key = ?1", key, size) end
  end
  --- Empties a box, which takes nothing more.
  function empty(self, box: Box)
    self:run("UPDATE box SET gone = 1, size = 0 WHERE key = ?1", box.key)
    self:run("DELETE FROM held WHERE box = ?1", box.key)
    for _, row in ipairs(self:rows("DELETE FROM piece WHERE box = ?1 RETURNING hash", box.key)) do
      local file = self:file(box.key, row:text(1))
      self.going[#self.going + 1] = file
    end
    if self:owns(box) then
      -- What was sealed to the owner's desk opens nowhere now, and nothing more is to be sealed to it.
      self:run("DELETE FROM owner")
      self:run("DELETE FROM ask WHERE number IN (SELECT number FROM feedback)")
      self:run("DELETE FROM feedback")
    end
  end

  --- Counts a write of `size` bytes: why it may not be today, or nil.
  function write(self, box: Box, size: integer): Web.Response?
    local now = self.now()
    local day = now // DAY_MS
    local writes, taken = if box.day == day then box.writes else 0 end, if box.day == day then box.taken else 0 end
    if writes >= self.limits.writes[box.kind]! or taken + size > DAY_TIMES * box.most then
      return refuse(429, "the box took in as much as it may in a day", { wait = ((day + 1) * DAY_MS - now + 999) // 1000 })
    end
    self:run("UPDATE box SET day = ?2, writes = ?3, taken = ?4 WHERE key = ?1", box.key, day, writes + 1, taken + size)
    return nil
  end

  --- Forgets who asked too long ago, and the networks of a day ago.
  function forget(self)
    local now = self.now()
    self:run("DELETE FROM feedback WHERE number IN (SELECT number FROM ask WHERE at < ?1)", now - self.limits.asked_ms)
    self:run("DELETE FROM ask WHERE at < ?1", now - self.limits.asked_ms)
    self:run("UPDATE ask SET network = '' WHERE at <= ?1 AND network <> ''", now - DAY_MS)
  end
  --- Drops what was sent and never held, and what is to be forgotten: every hour, where someone writes. It is whole by itself, before the
  --- request, as the files that it drops go last, and the request may bring one of them again.
  function tidy(self)
    local now = self.now()
    if now - self.tidied < TIDY_MS then return end
    self.tidied = now
    self:whole(function(): Web.Response
      self:forget()
      for _, row in ipairs(self:rows("SELECT DISTINCT box FROM piece WHERE at < ?1", now - DAY_MS // 2)) do
        self:clean(row:text(1), now - DAY_MS // 2)
      end
      return say(200, {})
    end)
  end

  --- The key that seals feedback, or nil where nobody would read it.
  function hears(self): string?
    local row = self:rows("SELECT key FROM owner")[1]
    return if row ~= nil then row:text(1) else nil end
  end
  --- Whether something waits for the owner by that `number`.
  function waits(self, number: integer): boolean
    return self:count("SELECT count(*) FROM feedback WHERE number = ?1", number) > 0
  end
  --- Makes the invite `name`, which `ms` ends: whether it `replaced` one, whose code serves no more, or nil where that has boxes.
  function add(self, name: string, hash: string, ms: integer): boolean?
    local there = self:rows("SELECT hash FROM invite WHERE name = ?1", name)[1]
    -- The answer to the same request may have been lost.
    if there ~= nil and there:text(1) == hash then return false end
    if hash == self.owner or self:count("SELECT count(*) FROM invite WHERE hash = ?1", hash) > 0 then
      return nil
    end
    if there ~= nil then
      if self:count("SELECT count(*) FROM box WHERE invite = ?1 AND gone = 0", there:text(1)) > 0 then
        return nil
      end
      self:finish(there:text(1))
    end
    self:run("INSERT INTO invite VALUES (?1, ?2, ?3)", name, hash, self.now() + ms)
    return there ~= nil
  end
  --- Ends the invite whose code has that `hash`. The boxes that it made are nobody's from now on.
  function finish(self, hash: string)
    self:run("UPDATE box SET invite = '' WHERE invite = ?1", hash)
    self:run("DELETE FROM invite WHERE hash = ?1", hash)
  end
  --- Invites as the owner is told of them: `made` is whether it ever made a desk, and `desk` how large its newest content is and when it came.
  function told(self, where: string, value: string): {More}
    local out: mut {More} = {}
    for i, row in ipairs(self:rows("SELECT name, until, (SELECT key FROM box WHERE invite = hash AND kind = 'desk' AND gone = 0), " ..
          "EXISTS (SELECT 1 FROM box WHERE invite = hash AND kind = 'desk') FROM invite WHERE " .. where .. " ORDER BY name LIMIT " ..
          tostring(self.limits.page), value)) do
      local newest = if row:null(3) then nil else self:held(row:text(3))[1] end
      out[i] = { name = row:text(1), ["until"] = row:integer(2), made = row:integer(4) == 1,
        desk = if newest ~= nil then { size = newest.size, at = newest.at } else Json.null end }
    end
    return out
  end
end

local NO_BOX <const>, NO_REQUEST <const> = "no such box", "no such request"

--- Has `work` answer with the box that is asked for, where there is one.
local function in_box(store: Store, asked: Asked, work: function(Box): Web.Response): Web.Response
  local box = store:box(asked.key)
  if box == nil then return refuse(404, NO_BOX) end
  if box.gone then return refuse(410, "the box was deleted") end
  return work(box)
end

--- Has `work` answer the owner alone.
local function by_owner(store: Store, asked: Asked, work: function(): Web.Response): Web.Response
  if not store:owns(store:box(asked.key)) then
    return refuse(403, "only the owner of the store invites")
  end
  return work()
end

--- Has `work` answer a desk, and with `owner` that of the owner alone.
local function by_desk(store: Store, asked: Asked, owner: boolean, work: function(Box): Web.Response): Web.Response
  local box = store:box(asked.key)
  if box == nil or box.kind ~= "desk" then
    return refuse(403, "only a stored desktop has feedback")
  end
  if box.gone then return refuse(410, "the box was deleted") end
  if owner and not store:owns(box) then
    return refuse(403, "only the owner of the store reads feedback")
  end
  return work(box)
end

--- The object that the body is, empty where it is none.
local function object(asked: Asked): {string: Json.Value}
  local held, _ = Json.decode_object(asked.body)
  return held or {}
end

--- A part of the path that the route names.
local function part(asked: Asked, name: string): string
  return asked.req.params[name] or ""
end

local function make(store: Store, asked: Asked): Web.Response
  local said = object(asked)
  local invite, kind = Json.string_of(said["invite"]), Json.string_of(said["kind"])
  if invite == nil or (kind ~= "desk" and kind ~= "door") then
    return refuse(400, "say the invite, and desk or door")
  end
  if store:box(asked.key) ~= nil then return refuse(409, "that key has or had a box") end
  local hash = Hash.hex_sha256(invite)
  local owner = hash == store.owner
  local may = if owner then store.limits.owner else store.limits.guest end
  local row = store:rows("SELECT until FROM invite WHERE hash = ?1", hash)[1]
  if not owner and row == nil then return refuse(403, "no such invite") end
  local function made(more: string): integer
    return store:count("SELECT count(*) FROM box WHERE invite = ?1" .. more, hash)
  end
  if not owner and kind == "desk" and row ~= nil and store.now() > row:integer(1) then
    return refuse(403, "the invite is over: ask for another")
  end
  if not owner and kind == "door" and made(" AND kind = 'desk' AND gone = 0") == 0 then
    return refuse(403, "a door needs a desk")
  end
  if made(" AND gone = 0 AND kind = " .. Sqlite.literal(kind)) >= (if kind == "desk" then may.desk else may.door end) then
    return refuse(403, "the invite has made all the " .. kind .. "s that it may")
  end
  if made("") >= MADE_MOST then return refuse(403, "the invite is used up") end
  store:run("INSERT INTO box (key, kind, invite, most) VALUES (?1, ?2, ?3, ?4)", asked.key, kind, hash, if kind == "door" then DOOR_MOST else may.bytes end)
  return say(201, {})
end

local function tell(store: Store, asked: Asked): Web.Response
  return in_box(store, asked, function(box: Box): Web.Response
    local held: mut {Json.Value} = {}
    for i, one in ipairs(store:held(box.key)) do
      held[i] = { number = one.number, at = one.at, size = one.size, pieces = Json.array(one.pieces) }
    end
    return say(200, { kind = box.kind, most = box.most, held = Json.array(held) })
  end)
end

local function delete(store: Store, asked: Asked): Web.Response
  local box = store:box(asked.key)
  if box == nil then return refuse(404, NO_BOX) end
  if not box.gone then store:empty(box) end
  return say(200, {})
end

local function give(store: Store, asked: Asked): Web.Response
  return in_box(store, asked, function(box: Box): Web.Response
    local hash = part(asked, "hash")
    if store:count("SELECT count(*) FROM piece WHERE box = ?1 AND hash = ?2", box.key, hash) == 0 then
      return refuse(404, "no such piece")
    end
    return bytes((assert(Fs.read(store:file(box.key, hash)))))
  end)
end

local function take(store: Store, asked: Asked): Web.Response
  local hash = part(asked, "hash")
  return in_box(store, asked, function(box: Box): Web.Response
    if hash ~= Hash.hex_sha256(asked.body) then
      return refuse(400, "the piece has another name than its hash")
    end
    if asked.body == "" then return refuse(400, "the piece is empty") end
    local there = store:count("SELECT count(*) FROM piece WHERE box = ?1 AND hash = ?2", box.key, hash) > 0
    local size = if there then 0 else #asked.body end
    -- What is held now and before, and what comes to be held.
    if box.size + size > 3 * box.most then
      return refuse(413, "the box is full", { most = box.most })
    end
    local late = store:write(box, size)
    if late ~= nil then return late end
    if there then
      -- It may be about to go, as nothing holds it.
      store:run("UPDATE piece SET at = ?3 WHERE box = ?1 AND hash = ?2", box.key, hash, store.now())
    else
      -- Its file is there before its row is: one with no row goes at the next start.
      assert(Fs.save(store:file(box.key, hash), asked.body))
      store:run("INSERT INTO piece VALUES (?1, ?2, ?3, ?4)", box.key, hash, store.now(), size)
      store:run("UPDATE box SET size = size + ?2 WHERE key = ?1", box.key, size)
    end
    return say(201, {})
  end)
end

--- The names of pieces that `value` lists, each once, or nil.
local function listed(value: Json.Value?): {string}?
  local list = Json.array_of(value)
  if list == nil or #list == 0 or #list > PIECES_MOST then return nil end
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for i, one in ipairs(list) do
    local name = Json.string_of(one)
    if name == nil or not is_hex(name, 64) or seen[name] == true then return nil end
    out[i] = name
    seen[name] = true
  end
  return out
end

local function hold(store: Store, asked: Asked): Web.Response
  local number = number_of(part(asked, "number"))
  if number == nil then return refuse(404, "no such address") end
  return in_box(store, asked, function(box: Box): Web.Response
    local pieces = listed(object(asked)["pieces"])
    if pieces == nil then
      return refuse(400, "say its pieces, " .. tostring(PIECES_MOST) .. " at most, each once")
    end
    local newest = store:held(box.key)[1]
    local last = if newest ~= nil then newest.number else 0 end
    local names = table.concat(pieces, " ")
    -- The answer to the same request may have been lost.
    if newest ~= nil and last == number and table.concat(newest.pieces, " ") == names then
      return say(200, {})
    end
    -- Another device wrote first. What it wrote stays, and this one must read it.
    if number ~= last + 1 then
      return refuse(409, "the box holds another number", { number = last })
    end
    local size = 0
    for _, name in ipairs(pieces) do
      local row = store:rows("SELECT size FROM piece WHERE box = ?1 AND hash = ?2", box.key, name)[1]
      if row == nil then return refuse(400, "a piece is not here", { piece = name }) end
      size = size + row:integer(1)
    end
    if size > box.most then
      return refuse(413, "that is more than the box may hold", { most = box.most })
    end
    local late = store:write(box, 0)
    if late ~= nil then return late end
    store:run("INSERT INTO held VALUES (?1, ?2, ?3, ?4, ?5)", box.key, number, store.now(), size, names)
    store:run("DELETE FROM held WHERE box = ?1 AND number < ?2", box.key, number - 1)
    store:clean(box.key, math.maxinteger)
    return say(201, {})
  end)
end

local function invite(store: Store, asked: Asked): Web.Response
  return by_owner(store, asked, function(): Web.Response
    local name, method = part(asked, "name"), asked.req.method
    if not is_name(name) then return refuse(404, "no such address") end
    if method == "PUT" then
      local hash = Json.string_of(object(asked)["hash"])
      if hash == nil or not is_hex(hash, 64) then return refuse(400, "say the hash of its code") end
      local replaced = store:add(name, hash, store.limits.unused_ms)
      return if replaced ~= nil then say(201, { replaced = replaced }) else refuse(409, "that invite is in use") end
    end
    local one = store:told("name = ?1", name)[1]
    if one == nil then return refuse(404, "no such invite") end
    if method == "GET" then
      local out: mut {string: Json.Value} = { now = store.now() }
      for field, value in pairs(one) do
        out[field] = value
      end
      return say(200, out)
    end
    local hash = store:rows("SELECT hash FROM invite WHERE name = ?1", name)[1]!:text(1)
    for _, row in ipairs(store:rows("SELECT key FROM box WHERE invite = ?1 AND gone = 0", hash)) do
      store:empty(store:box(row:text(1))!)
    end
    store:finish(hash)
    return say(200, {})
  end)
end

local function invites(store: Store, asked: Asked): Web.Response
  return by_owner(store, asked, function(): Web.Response
    local rows = store:told("name > ?1", part(asked, "after"))
    return say(200, { now = store.now(), invites = Json.array(rows), more = #rows == store.limits.page })
  end)
end

--- What waits, for the owner, and for others the key to seal more with.
local function waiting(store: Store, asked: Asked): Web.Response
  return by_desk(store, asked, false, function(box: Box): Web.Response
    local owner = store:owns(box)
    local out: mut {string: Json.Value} = { now = store.now(), owner = owner, key = store:hears() or Json.null }
    if owner then
      local list: mut {Json.Value} = {}
      for i, row in ipairs(store:rows("SELECT number, name, at, size, number IN (SELECT number FROM ask) FROM feedback " ..
            "WHERE number NOT IN (SELECT number FROM ask WHERE at < ?1) ORDER BY number", store.now() - store.limits.asked_ms)) do
        list[i] = { number = row:integer(1), name = row:text(2), at = row:integer(3), size = row:integer(4), asks = row:integer(5) == 1 }
      end
      out["feedback"] = Json.array(list)
    end
    return say(200, out)
  end)
end

--- Has feedback be sealed with a key from now on. What waits is for the one before, and stays.
local function hear(store: Store, asked: Asked): Web.Response
  return by_desk(store, asked, true, function(_: Box): Web.Response
    local key = Json.string_of(object(asked)["key"])
    if key == nil or not is_hex(key, HEARS) then return refuse(400, "say the key") end
    store:run("DELETE FROM owner")
    store:run("INSERT INTO owner VALUES (?1)", key)
    return say(201, {})
  end)
end

--- Keeps feedback of a desk. What was sent is counted by itself, as the owner deletes it.
local function send(store: Store, asked: Asked): Web.Response
  return by_desk(store, asked, false, function(box: Box): Web.Response
    local now = store.now()
    -- Not 429, at which a desktop saves no more for a while.
    if asked.body == "" then return refuse(403, "the feedback is empty") end
    store:run("DELETE FROM sent WHERE at < ?1", now - DAY_MS)
    if store:hears() == nil then return refuse(403, NOBODY) end
    if store:count("SELECT count(*) FROM sent WHERE invite = ?1", box.invite) >= store.limits.said_day then
      return refuse(403, "that is all for today: " .. tostring(store.limits.said_day) .. " in a day")
    end
    if store:count("SELECT count(*) FROM feedback WHERE number NOT IN (SELECT number FROM ask)") >= store.limits.said_most then
      return refuse(403, "too much waits for the owner already: try again in some days")
    end
    local from = store:rows("SELECT name FROM invite WHERE hash = ?1", box.invite)[1]
    store:run("INSERT INTO sent VALUES (?1, ?2)", box.invite, now)
    store:run("INSERT INTO feedback (name, at, size, body) VALUES (?1, ?2, ?3, ?4)", if from ~= nil then from:text(1) else "" end, now, #asked.body, Sqlite.blob(asked.body))
    return say(201, {})
  end)
end

--- Has the one who asked in `number` be invited by that `name`, for as long as one waits: why not, or nil.
local function agree(store: Store, number: integer, name: string): string?
  local one = store:rows("SELECT hash FROM ask WHERE number = ?1", number)[1]
  local there = if one ~= nil then store:rows("SELECT name, until > ?2 FROM invite WHERE hash = ?1", one:text(1), store.now())[1] else nil end
  if there ~= nil and there:integer(2) == 0 then
    return "that invite is over: they can ask again"
  end
  if there ~= nil then
    return if there:text(1) == name then nil else "they are invited already, as " .. there:text(1) end
  end
  if one == nil or not store:waits(number) then return "nobody asks for an invite there" end
  -- Another one's invite is not replaced by this.
  if store:count("SELECT count(*) FROM invite WHERE name = ?1", name) > 0 or store:add(name, one:text(1), store.limits.asked_ms) == nil then
    return "an invite by that name is there already: say another name"
  end
  store:run("UPDATE ask SET network = '', at = ?2 WHERE number = ?1", number, store.now())
  store:run("DELETE FROM feedback WHERE number = ?1", number)
  return nil
end

local function feedback(store: Store, asked: Asked): Web.Response
  return by_desk(store, asked, true, function(_: Box): Web.Response
    local number, method = number_of(part(asked, "number")), asked.req.method
    if number == nil then return refuse(404, "no such address") end
    if method == "PUT" then
      local name = Json.string_of(object(asked)["name"])
      if name == nil or not is_name(name) then return refuse(400, "say a name") end
      local why = agree(store, number, name)
      return if why ~= nil then refuse(409, why) else say(201, {}) end
    end
    local row = store:rows("SELECT body FROM feedback WHERE number = ?1", number)[1]
    if row == nil then return refuse(404, "no such feedback") end
    if method == "GET" then return bytes(row:blob(1)) end
    store:run("DELETE FROM feedback WHERE number = ?1", number)
    return say(200, {})
  end)
end

--- What the key, which may have asked, may know: the owner's key, whether it `waits`, and whether there was a `yes` whose invite still serves.
local function answer(store: Store, asked: Asked): Web.Response
  local row = store:rows("SELECT number IN (SELECT number FROM feedback), hash IN (SELECT hash FROM invite WHERE until > ?2) FROM ask WHERE key = ?1 AND at >= ?3",
    asked.key, store.now(), store.now() - store.limits.asked_ms)[1]
  return say(200, { key = store:hears() or Json.null, waits = row ~= nil and row:integer(1) == 1, yes = row ~= nil and row:integer(2) == 1 })
end

--- Keeps that the key asks for an invite. Its network is kept for a day.
local function ask(store: Store, asked: Asked): Web.Response
  local hash, words = asked.body:sub(1, 64), asked.body:sub(65)
  if words == "" or #asked.body > ASKED_SIZE or not is_hex(hash, 64) then
    return refuse(400, "say the hash of a code, and some words")
  end
  store:forget()
  if store:count("SELECT count(*) FROM ask WHERE key = ?1", asked.key) > 0 then
    return say(201, {})
  end
  if store:hears() == nil then return refuse(403, NOBODY) end
  local client = asked.req.client
  local network = network_of(if client ~= nil then client.host else "" end)
  if store:count("SELECT count(*) FROM ask WHERE network = ?1 AND network <> ''", network) >= store.limits.asked_day then
    return refuse(403, "your network asked often enough today: try again tomorrow")
  end
  if store:count("SELECT count(*) FROM feedback WHERE number IN (SELECT number FROM ask)") >= store.limits.asked_most then
    return refuse(403, "too many wait for an answer already: try again in some days")
  end
  local now = store.now()
  store:run("INSERT INTO feedback (name, at, size, body) VALUES ('', ?1, ?2, ?3)", now, #words, Sqlite.blob(words))
  store:run("INSERT INTO ask VALUES (?1, ?2, ?3, ?4, ?5)", store.db:last_insert_rowid(), asked.key, hash, network, now)
  return say(201, {})
end

--- Has `work` answer what the box's own key signed, and nothing else. The body of who has no box is read only with `strangers`: all share the
--- room of one program, so nobody is to fill it with bodies that wait.
local function with_key(store: Store, requests: Attempts.Tally, coming: mut {string: integer}, strangers: boolean, work: function(Store, Asked): Web.Response): Web.Handler
  return function(req: Web.Request): Web.Response
    if requests:add(Attempts.client_key(req), 1) > store.limits.minute then
      return refuse(429, "too many requests", { wait = 60 })
    end
    local key = req.params["key"] or ""
    if not is_hex(key, 64) or req.query_string ~= "" then return refuse(404, "no such address") end
    local time, hash, signature = (req:header("authorization") or ""):match("^Cosmic (%d+) (%x+) (%x+)$")
    if time == nil or hash == nil or signature == nil or #time ~= 13 or not is_hex(hash, 64) or not is_hex(signature, 128) then
      return refuse(401, "the request is not signed")
    end
    local public, _ = Key.public("ed25519", Codec.unhex(key)!)
    if public == nil or not public:verify(signed(req.host or "", req.method, req.path, time, hash), Codec.unhex(signature)!) then
      return refuse(401, "the signature is not that of this box")
    end
    -- The device's clock may be wrong: it learns what time it is here.
    if math.abs(store.now() - math.tointeger(tonumber(time))!) > SKEW_MS then
      return refuse(401, "the request is of another time", { now = store.now() })
    end
    -- What reads alone writes nothing: it is to be answered also on a day in which Cloudflare takes no more.
    if req.method ~= "GET" then store:tidy() end
    local box = store:box(key)
    local lives = box ~= nil and not box.gone
    if not strangers and not lives then
      -- No work goes on without a box, so each says why not.
      return store:whole(function(): Web.Response
        return work(store, { req = req, key = key, body = "" })
      end)
    end
    -- Who has a box finds room, whatever strangers do.
    local client = req.client
    local from = if lives then key else network_of(if client ~= nil then client.host else "" end) end
    local all = if lives then "boxes" else "strangers" end
    if (coming[from] or 0) >= COMING_MOST or (not lives and (coming[all] or 0) >= STRANGERS_MOST) then
      return refuse(429, "too many requests at once", { wait = 60 })
    end
    local function count(by: integer)
      for _, name in ipairs({ from, all }) do
        local now = (coming[name] or 0) + by
        if now > 0 then coming[name] = now else coming[name] = nil end
      end
    end
    count(1)
    local body, _ = req:bytes()
    count(-1)
    if body == nil then return refuse(400, "the body did not come") end
    if Hash.hex_sha256(body) ~= hash then
      return refuse(400, "the body is not the one that was signed")
    end
    return store:whole(function(): Web.Response
      return work(store, { req = req, key = key, body = body })
    end)
  end
end

--- Has no answer be kept by who is on its way.
local function not_kept(inner: Web.Handler): Web.Handler
  return function(req: Web.Request): Web.Response
    local res = inner(req)
    Web.set_header(res, "Cache-Control", "no-store")
    Web.set_header(res, "X-Content-Type-Options", "nosniff")
    return res
  end
end

--- The store that `spec.dir` keeps, as an app.
function Boxes.app(spec: Boxes.Spec): (Web.App) | (nil, Failure)
  if not is_hex(spec.owner, 64) then
    return nil, Failure.new("the owner is the SHA-256 of a code, 64 letters of hex")
  end
  local made, why = Fs.mkdirs(spec.dir .. "/pieces")
  if made == nil then return nil, why end
  local db, closed = Sqlite.open(spec.dir .. "/boxes.db", { writable = true, schema = SCHEMA })
  if db == nil then return nil, closed end
  local store: Store = { db = db, dir = spec.dir, owner = spec.owner, limits = spec.limits or Boxes.LIMITS, tidied = 0, going = {},
    now = spec.now or function(): integer return Clock.now_ns() // 1000000 end }
  -- What was cut off where a piece had a file and no row.
  for _, name in ipairs(assert(Fs.list(spec.dir .. "/pieces"))) do
    if store:count("SELECT count(*) FROM piece WHERE box = ?1 AND hash = ?2", name:sub(1, 64), name:sub(66)) == 0 then
      assert(Fs.remove(spec.dir .. "/pieces/" .. name))
    end
  end
  local requests = Attempts.tally{ window_ns = Clock.minutes(1) }
  local coming: mut {string: integer} = {}
  local function route(method: string, path: string, work: function(Store, Asked): Web.Response, most?: integer): Web.Route
    return Web.route(method, "/1/:key" .. path, with_key(store, requests, coming, work == make or work == ask, work), { body_limit = most or ASK_MOST })
  end
  return Web.app{
    routes = {
      route("POST", "", make), route("GET", "", tell), route("DELETE", "", delete),
      route("PUT", "/piece/:hash", take, PIECE_MOST), route("GET", "/piece/:hash", give),
      route("PUT", "/:number", hold),
      route("PUT", "/invite/:name", invite), route("GET", "/invite/:name", invite), route("DELETE", "/invite/:name", invite),
      route("GET", "/invites", invites), route("GET", "/invites/:after", invites),
      route("GET", "/feedback", waiting), route("PUT", "/feedback", hear), route("POST", "/feedback", send, PIECE_MOST),
      route("GET", "/feedback/:number", feedback), route("PUT", "/feedback/:number", feedback), route("DELETE", "/feedback/:number", feedback),
      route("GET", "/ask", answer), route("POST", "/ask", ask),
    },
    middleware = {
      not_kept,
      Cors.middleware{
        allow_origins = { "https://use.cosmic.as", "https://cosmic-desktop.cosmic-as.workers.dev" },
        allow_origin = function(origin: string): boolean
          return origin:match("^http://localhost:%d+$") ~= nil
        end,
        allow_methods = { "GET", "POST", "PUT", "DELETE" }, allow_headers = { "Authorization", "Content-Type" }, max_age_seconds = 86400,
      },
    },
    trusted_proxy = { "loopback" },
    trailing_slash = "strict",
    builtin = false,
    error_view = function(_: Web.Request, status: integer, detail: string): Web.Response
      return refuse(status, if status >= 500 then "the store does not answer now" elseif status == 405 then NO_REQUEST elseif status == 404 then "no such address" else detail end)
    end,
  }
end

return Boxes
