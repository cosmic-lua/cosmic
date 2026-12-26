--- Keeps the desktop, sealed, at a server that can open none of it (desktop/store), and brings it to another device.
---
--- A random key stands for the desktop. What signs for its box at the server and what seals its pieces are derived from it. A
--- second box, the door, holds that key, sealed by what a passkey alone gives; and the door's name comes from that too, so another
--- device with the passkey needs nothing else.
---
--- The desktop goes as one database in pieces. Each piece is sealed by itself, and the same bytes give the same sealed piece, so a
--- save sends what changed. The first piece lists the others and is bound to the box and to the number of the save: the server can
--- give an old save under no new number. Each save names those that it follows. So a device sees where the server went back, or gave two devices
--- different ones: it then asks the person, and all that differs is kept. A device that is new can only show the person the date.
---
--- Never change what is derived here, or how: desktops that are stored would not open.

local Carry = require("cmd.cosmic.tabos.carry")
local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")

--- What the browser got: its status, and its bytes.
local record Reply
  status: integer
  body: string
end

--- Has the browser send a request with those bytes.
local type Send = function(method: string, url: string, headers: {string: string}, body: string): (Reply) | (nil, Failure)

--- A save at the server.
local record Save
  number: integer
  --- When it was made, by the clock of the device that made it, in milliseconds since 1970.
  at: integer
  --- The bytes of its database.
  size: integer
  --- The names of its pieces, in their order; one that comes twice is here twice.
  pieces: {string}
  --- The names of the saves before it, the newest first ([`called`]).
  after: string
end

--- How the server stands beside this device.
local record News
  --- The save there that is not the last one that this device has seen, or nil.
  newer?: Save
  --- Whether something changed here since that last one, or it is not known what did.
  changed: boolean
  --- Whether that save does not follow the last one: the server went back, or it is long ago.
  apart: boolean
end

--- What came of a save.
local record Saved
  --- Whether the desktop was saved.
  saved: boolean
  --- The save of another device that is in the way.
  newer?: Save
end

--- The keys of a box: `sign` signs for it, and its name is the public half.
local record Box
  sign: Key.Secret
  name: string
end

--- What a door holds: the key of a desktop, and the invite that made its box, which a door more takes.
local record Door
  box: Box
  key: string
  invite: string
end

--- An invite that was made now.
local record Link
  --- What the link has, which the server never learns before it is used.
  code: string
  --- Whether it took the place of one by the same name, whose link serves no more.
  replaced: boolean
end

--- An invite as the server tells its owner of it.
local record Invite
  name: string
  --- How long it may still make a desktop, in milliseconds: less than 0 once that is over.
  left: integer
  --- Whether it ever made a desktop.
  used: boolean
  --- How long ago its desktop was saved, in milliseconds, and how large that is; nil where it has none, or nothing is in it.
  since?: integer
  size?: integer
end

local VERSION <const> = "cosmic store 1"
--- The bytes of the database in a piece: sealed, and where zstd gains nothing, it is still no more than the 1 MiB that the server takes.
local PIECE <const> = 250 * 4096
--- What a piece unpacks to at most, and the most bytes that all of them do.
local LIST_MOST <const>, MOST <const> = 1 << 20, 1 << 28
--- The doors that one passkey may have had: the server never opens one again that was deleted.
local DOORS_MOST <const> = 20
--- What the code of an invite is written with, 32 letters and digits that look unlike, and how many it has.
local LETTERS <const>, CODE <const> = "abcdefghijkmnpqrstuvwxyz23456789", 25
--- How many letters of names a save has of those that it follows, 20,000 of them: a device that was away for more asks the person. Where the server
--- parts two devices, a name of 8 letters fits by chance once in 200,000 times at most.
local AFTER_MOST <const> = 20000 * 9

--- The object that `text` is, empty where it is none.
local function object(text: string): {string: Json.Value}
  local held, _ = Json.decode_object(text)
  return held or {}
end

--- What stands for the pieces of a save.
local function digest(pieces: {string}): string
  return Hash.hex_sha256(table.concat(pieces, " "))
end

--- What the save `number` of those pieces is called in the ones that follow it. Two with the same pieces are two saves.
local function called(number: integer, pieces: {string}): string
  return Hash.hex_sha256(tostring(number) .. " " .. digest(pieces)):sub(1, 8)
end

--- Those that a save after the one of that `number` and those `pieces` follows, which itself follows `after`.
local function followed(number: integer, pieces: {string}, after: string): string
  return (called(number, pieces) .. " " .. after):sub(1, AFTER_MOST)
end

--- A save as this device knows it: its number, when it came, the mark of the desktop then, and its pieces. The number is 0 for none.
local record Known
  number: integer
  at: integer
  mark: string
  pieces: {string}
end

--- The boxes, the pieces and the keys of the desktop that is stored.
local class Store
  keys: Home.Keys
  files: Home.Files
  --- The directory of both databases, and one for files that go again.
  dir: string
  work: string
  --- The server's address, as https://NAME.
  origin: string
  send: Send
  --- How far the server's clock is ahead of this one, in milliseconds.
  mut ahead: integer
  --- Held by what reads or writes the desktop.
  turn: Poll.Lock
  --- The pieces that the server took since the last save, which it need not be sent again.
  mut took: mut {string: boolean}
  --- Until when, on the clock that only goes on, no save goes by itself, as the server says; and the mark of a desktop that was too large for it.
  mut wait: integer
  mut full: string
  --- How many [`Stored.settle`] are on their way with nothing changed here yet, and how often what is here was told to go on: what was on its
  --- way then changes nothing.
  mut settling: integer
  mut stays: integer

  --- A string that the store holds by `name`, "" for none.
  function kept(self, name: string): string
    local held = self.keys:read(name)
    return if held is string then held else "" end
  end

  --- Whether this device keeps its desktop at the server.
  function on(self): boolean
    return self:kept("store.on") ~= ""
  end

  --- The save that is kept by `name`: `store.last`, the last one that this device made or took, or `store.tried`, whose answer may be lost.
  function known(self, name: string): Known
    local held = object(self:kept(name))
    local pieces: mut {string} = {}
    for i, one in ipairs(Json.array_of(held["pieces"]) or {}) do
      pieces[i] = Json.string_of(one) or ""
    end
    return { number = Json.integer_of(held["number"]) or 0, at = Json.integer_of(held["at"]) or 0, mark = Json.string_of(held["mark"]) or "", pieces = pieces }
  end

  --- Keeps `save` by `name`, with `more`.
  function keep(self, name: string, save: Known, more: {string: string}): (true) | (nil, Failure)
    local list: mut {Json.Value} = {}
    for i, one in ipairs(save.pieces) do
      list[i] = one
    end
    local text, why = Json.encode({ number = save.number, at = save.at, mark = save.mark, pieces = Json.array(list) })
    if text == nil then return nil, why end
    local all: mut {string: string} = { [name] = text }
    for one, value in pairs(more) do
      all[one] = value
    end
    return self.keys:write_all(all)
  end

  --- Has `save` be the last one from now on, which follows `after`. `new` is whether its files and keys are those that were noted ([`Carry.note`]).
  function note(self, save: Known, after: string, new: boolean): (true) | (nil, Failure)
    self.took = {}
    return self.keys.db:transact(function(): (true) | (nil, Failure)
      local ok, why = self:keep("store.last", save, { ["store.tried"] = "", ["store.after"] = after })
      if ok == nil then return nil, why end
      if not new then return true end
      return Carry.agreed(self.keys)
    end)
  end

  --- Sends a request that `box` signs.
  function ask(self, box: Box, method: string, path: string, body: string): (Reply) | (nil, Failure)
    local host = self.origin:gsub("^https?://", "")
    local whole = "/1/" .. box.name .. path
    local hash = Hash.hex_sha256(body)
    local reply: Reply? = nil
    for _ = 1, 2 do
      local time = ("%013d"):format(Clock.now_ns() // 1000000 + self.ahead)
      local signature = Codec.hex(box.sign:sign(table.concat({ VERSION, host, method, whole, time, hash, "" }, "\n")))
      local got, why = self.send(method, self.origin .. whole, { authorization = "Cosmic " .. time .. " " .. hash .. " " .. signature }, body)
      if got == nil then return nil, why end
      reply = got
      local now = if got.status == 401 then Json.integer_of(object(got.body)["now"]) else nil end
      if now == nil then break end
      self.ahead = now - Clock.now_ns() // 1000000
    end
    return reply!
  end
end

--- Forgets here that the desktop is stored. An invite that it asked for may still serve.
local function forgotten(store: Store): (true) | (nil, Failure)
  local ok, why = Carry.apart(store.keys)
  if ok == nil then return nil, why end
  return store.keys.db:run("DELETE FROM keep WHERE name LIKE 'store.%' AND name <> 'store.ask'")
end

--- Why the server did not do what it was asked. A desktop that was deleted there goes on here, stored no more.
local function refused(store: Store, reply: Reply): Failure
  if reply.status == 410 then
    local _, _ = forgotten(store)
    return Failure.new("the stored desktop was deleted: this one goes on, and is not stored")
  end
  local more = object(reply.body)
  if reply.status == 429 then
    store.wait = Clock.monotonic_ns() + Clock.seconds(math.min(math.max(Json.integer_of(more["wait"]) or 60, 60), 86400))
  end
  local said = Json.string_of(more["why"])
  return Failure.new("the store refused: " .. (if said ~= nil then (said:sub(1, 200):gsub("[^%w%p ]", " ")) else "status " .. tostring(reply.status) end))
end

--- 32 bytes for the use `what`, derived from `key`.
local function derived(key: string, what: string): string
  return Hash.hkdf("sha256", key, "", VERSION .. ": " .. what, 32)
end

local function box_of(seed: string): Box
  local sign = assert(Key.secret("ed25519", seed))
  return { sign = sign, name = Codec.hex(sign.public.bytes) }
end

--- The box of the desktop that `key` stands for.
local function desk_of(key: string): Box
  return box_of(derived(key, "the name of a desk"))
end

--- `text`, packed and sealed for the use `what`, and bound to `to`. The nonce comes from the bytes, so that the same ones are sealed the
--- same, and two texts never have one nonce.
local function seal(key: string, what: string, to: string, text: string): (string) | (nil, Failure)
  local packed, why = Compress.encode("zstd", text)
  if packed == nil then return nil, why end
  local about = VERSION .. "\n" .. what .. "\n" .. to
  local nonce = Hash.hmac("sha256", derived(key, "the nonces of a " .. what), string.pack(">s4", about) .. packed):sub(1, Cipher.extended_nonce_length)
  return nonce .. Cipher.seal("xchacha20-poly1305", derived(key, "the seal of a " .. what), nonce, packed, about)
end

local function unseal(key: string, what: string, to: string, sealed: string, most: integer): (string) | (nil, Failure)
  local length = Cipher.extended_nonce_length
  local packed = if #sealed < length + Cipher.tag_length then nil else
    Cipher.open("xchacha20-poly1305", derived(key, "the seal of a " .. what), sealed:sub(1, length), sealed:sub(length + 1), VERSION .. "\n" .. what .. "\n" .. to) end
  if packed == nil then
    return nil, Failure.mismatch("what the store gave is not what was saved")
  end
  return Compress.decode("zstd", packed, { max_bytes = most })
end

--- Removes `path` when what holds it ends.
local function removed(path: string): Defer
  return Defer.new(function() local _, _ = Fs.remove(path) end)
end

local record Doors
  --- The door of the passkey, where it has one.
  door?: Door
  --- The box that its next one would have.
  free: Box
  --- The key that seals that one.
  key: string
end

--- The door that the passkey's `secret` opens, and where the next one goes.
local function doors(store: Store, secret: string): (Doors) | (nil, Failure)
  for number = 1, DOORS_MOST do
    local key = derived(secret, "door " .. tostring(number))
    local box = box_of(derived(key, "the name of a door"))
    local got, why = store:ask(box, "GET", "", "")
    if got == nil then return nil, why end
    if got.status == 410 then continue end
    if got.status == 404 then return { free = box, key = key, door = nil } end
    if got.status ~= 200 then return nil, refused(store, got) end
    local held = Json.array_of(object(got.body)["held"]) or {}
    local pieces = Json.array_of((Json.object_of(held[1]) or {})["pieces"]) or {}
    local name = Json.string_of(pieces[1])
    -- A door that was made and not hung: nothing is behind it.
    if name == nil then return { free = box, key = key, door = nil } end
    local piece, why2 = store:ask(box, "GET", "/piece/" .. name, "")
    if piece == nil then return nil, why2 end
    if piece.status ~= 200 then return nil, refused(store, piece) end
    local text, why3 = unseal(key, "door", box.name, piece.body, LIST_MOST)
    if text == nil then return nil, why3 end
    local said = object(text)
    local desk = Codec.unhex(Json.string_of(said["key"]) or "")
    if desk == nil or #desk ~= 32 then
      return nil, Failure.mismatch("what the store gave is not what was saved")
    end
    return { free = box, key = key, door = { box = box, key = desk, invite = Json.string_of(said["invite"]) or "" } }
  end
  return nil, Failure.new("this passkey had too many stored desktops: make another passkey")
end

--- Makes a box, or finds the one that was made when the answer was lost.
local function made(store: Store, box: Box, kind: string, invite: string): (true) | (nil, Failure)
  local body, why = Json.encode({ invite = invite, kind = kind })
  if body == nil then return nil, why end
  local got, why2 = store:ask(box, "POST", "", body)
  if got == nil then return nil, why2 end
  if got.status == 201 then return true end
  if got.status == 409 then
    local there, why3 = store:ask(box, "GET", "", "")
    if there == nil then return nil, why3 end
    if there.status == 200 then return true end
    return nil, refused(store, there)
  end
  return nil, refused(store, got)
end

--- Sends the piece `sealed` to `box`: its name.
local function put(store: Store, box: Box, sealed: string): (string) | (nil, Failure)
  local name = Hash.hex_sha256(sealed)
  local got, why = store:ask(box, "PUT", "/piece/" .. name, sealed)
  if got == nil then return nil, why end
  -- The box is full of what nothing holds, which goes in time.
  if got.status == 413 then store.wait = Clock.monotonic_ns() + Clock.hours(1) end
  if got.status ~= 201 then return nil, refused(store, got) end
  return name
end

--- Has `box` hold `pieces` as the save `number`: what it said.
local function hold(store: Store, box: Box, number: integer, pieces: {string}): (Reply) | (nil, Failure)
  local list: mut {Json.Value} = {}
  local seen: mut {string: boolean} = {}
  for _, name in ipairs(pieces) do
    if seen[name] == nil then list[#list + 1] = name end
    seen[name] = true
  end
  local body, why = Json.encode({ pieces = Json.array(list) })
  if body == nil then return nil, why end
  return store:ask(box, "PUT", "/" .. tostring(number), body)
end

--- Keeps the key of a door that this device made or opened, to delete it with the desktop.
local function known_door(store: Store, key: string): (true) | (nil, Failure)
  local name, held = Codec.hex(key), store:kept("store.doors")
  if held:find(name, 1, true) ~= nil then return true end
  return store.keys:write("store.doors", held .. name .. "\n")
end

--- Gives the passkey of `secret` a door to the desktop of `key`.
local function hang(store: Store, secret: string, key: string, invite: string): (true) | (nil, Failure)
  local found, why = doors(store, secret)
  if found == nil then return nil, why end
  local door = found.door
  if door ~= nil then
    if door.key == key then return known_door(store, found.key) end
    return nil, Failure.new("this passkey has a stored desktop already: `cosmic desktop store open` says how to open it")
  end
  local ok, why2 = made(store, found.free, "door", invite)
  if ok == nil then return nil, why2 end
  local text, why3 = Json.encode({ key = Codec.hex(key), invite = invite })
  if text == nil then return nil, why3 end
  local sealed, why4 = seal(found.key, "door", found.free.name, text)
  if sealed == nil then return nil, why4 end
  local name, why5 = put(store, found.free, sealed)
  if name == nil then return nil, why5 end
  local held, why6 = hold(store, found.free, 1, { name })
  if held == nil then return nil, why6 end
  if held.status ~= 201 and held.status ~= 200 then return nil, refused(store, held) end
  return known_door(store, found.key)
end

--- The newest save of the desktop of `key`, or false where there is none yet.
local function newest(store: Store, key: string): (Save | false) | (nil, Failure)
  local box = desk_of(key)
  local got, why = store:ask(box, "GET", "", "")
  if got == nil then return nil, why end
  if got.status == 404 then
    return nil, Failure.new("the store does not have this desktop any more: " .. (if store:on() then "`cosmic desktop store off`, then " else "" end) .. "`cosmic desktop store on` stores the one here")
  end
  if got.status ~= 200 then return nil, refused(store, got) end
  local held = Json.object_of((Json.array_of(object(got.body)["held"]) or {})[1])
  if held == nil then return false end
  local number, first = Json.integer_of(held["number"]) or 0, Json.string_of((Json.array_of(held["pieces"]) or {})[1]) or ""
  local piece, why2 = store:ask(box, "GET", "/piece/" .. first, "")
  if piece == nil then return nil, why2 end
  if piece.status ~= 200 then return nil, refused(store, piece) end
  local text, why3 = unseal(key, "list", box.name .. "\n" .. tostring(number), piece.body, LIST_MOST)
  if text == nil then return nil, why3 end
  local list = object(text)
  local pieces: mut {string} = {}
  for i, name in ipairs(Json.array_of(list["pieces"]) or {}) do
    pieces[i] = Json.string_of(name) or ""
  end
  return { number = number, at = Json.integer_of(list["at"]) or 0, size = Json.integer_of(list["size"]) or 0, pieces = pieces, after = Json.string_of(list["after"]) or "" }
end

--- What the server has that this device has not seen.
local function news(store: Store): (News) | (nil, Failure)
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local mark, why = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why end
  local save, why2 = newest(store, key)
  if save == nil then return nil, why2 end
  local last, tried = store:known("store.last"), store:known("store.tried")
  if save == false then
    if last.number == 0 then return { changed = mark ~= last.mark, apart = false, newer = nil } end
    -- It lost all: this device begins anew.
    local gone, why4 = Carry.apart(store.keys)
    if gone == nil then return nil, why4 end
    gone, why4 = store:note({ number = 0, at = 0, mark = "", pieces = {} }, "", false)
    if gone == nil then return nil, why4 end
    return { changed = true, apart = false, newer = nil }
  end
  local function has(one: Known): boolean
    return (save.number == one.number and digest(save.pieces) == digest(one.pieces)) or save.after:find(called(one.number, one.pieces), 1, true) ~= nil
  end
  -- One whose answer was lost, and which the server took, is the last one that this device made.
  if tried.number > last.number and save.number >= tried.number and has(tried) then
    local ok, why3 = store:note(tried, if last.number > 0 then followed(last.number, last.pieces, store:kept("store.after")) else "" end, true)
    if ok == nil then return nil, why3 end
    last = tried
  end
  local changed = mark ~= last.mark
  local same = digest(save.pieces) == digest(last.pieces)
  if save.number == last.number and same then
    return { changed = changed, apart = false, newer = nil }
  end
  if last.number > 0 and save.number > last.number and same then
    local ok, why3 = store:note({ number = save.number, at = save.at, mark = last.mark, pieces = save.pieces }, save.after, false)
    if ok == nil then return nil, why3 end
    return { changed = changed, apart = false, newer = nil }
  end
  local follows = save.number > last.number and has(last)
  return { changed = changed or not follows, apart = not follows, newer = save }
end

--- Sends the database in the file `path` to `box`, but for the pieces that the server has: the names of all.
local function sent(store: Store, key: string, box: Box, path: string, known: {string: boolean}): ({string}) | (nil, Failure)
  local opened, why = Fs.open_read(path)
  if opened == nil then return nil, why end
  local file <close> = opened
  local names: mut {string} = {}
  local left = 0
  while left == 0 do
    local parts: mut {string} = {}
    left = PIECE
    while left > 0 do
      local part, why2 = file:read(left)
      if part == nil then return nil, why2 end
      if part == false then break end
      parts[#parts + 1] = part
      left = left - #part
    end
    if #parts == 0 then break end
    local sealed, why3 = seal(key, "piece", "", table.concat(parts))
    if sealed == nil then return nil, why3 end
    local name = Hash.hex_sha256(sealed)
    if known[name] == nil and store.took[name] == nil then
      local took, why4 = put(store, box, sealed)
      if took == nil then return nil, why4 end
      store.took[name] = true
    end
    names[#names + 1] = name
  end
  return names
end

--- Saves the desktop where something changed since the last save, or where `always`: whether it was saved, or the save of another device
--- that is in the way.
local function save(store: Store, always: boolean): (Saved) | (nil, Failure)
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local box = desk_of(key)
  local mark, why = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why end
  if not always then
    if mark == store:known("store.last").mark then return { saved = false } end
    if mark == store.full then return nil, Failure.new("it is larger than the store takes") end
    if Clock.monotonic_ns() < store.wait then
      return nil, Failure.new("the store takes no more for now")
    end
  end
  -- The server would take the next number also after it went back, and the answer to the last save may be lost: what it has is looked at first.
  local now, why3 = news(store)
  if now == nil then return nil, why3 end
  if now.newer ~= nil then return { saved = false, newer = now.newer } end
  local last = store:known("store.last")
  local number = last.number + 1
  -- What is noted next is not what was tried then.
  local ok, why4 = store.keys:write("store.tried", "")
  if ok == nil then return nil, why4 end
  local path = store.work .. "/stored.db"
  -- What it stands for is what goes: something may have changed while the server was asked.
  mark, why = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why end
  local _ <close> = removed(path)
  local size, why2 = Carry.gather(store.dir, path)
  if size == nil then return nil, why2 end
  ok, why4 = Carry.note(store.keys, path)
  if ok == nil then return nil, why4 end
  local at = Clock.now_ns() // 1000000
  local after = if last.number > 0 then followed(last.number, last.pieces, store:kept("store.after")) else "" end
  -- What the server still has is not sent again, but for once where it says that a piece is not there.
  local known: mut {string: boolean} = {}
  for _, name in ipairs(last.pieces) do
    known[name] = true
  end
  for _ = 1, 2 do
    local names, why5 = sent(store, key, box, path, known)
    if names == nil then return nil, why5 end
    local list: mut {Json.Value} = {}
    for i, name in ipairs(names) do
      list[i] = name
    end
    local text, why7 = Json.encode({ at = at, size = size, pieces = Json.array(list), after = after })
    if text == nil then return nil, why7 end
    local sealed, why8 = seal(key, "list", box.name .. "\n" .. tostring(number), text)
    if sealed == nil then return nil, why8 end
    local first, why9 = put(store, box, sealed)
    if first == nil then return nil, why9 end
    local all: mut {string} = { first }
    for _, name in ipairs(names) do
      all[#all + 1] = name
    end
    -- Its answer may be lost, and what is here may be another by the next one.
    ok, why4 = store:keep("store.tried", { number = number, at = at, mark = mark, pieces = names }, {})
    if ok == nil then return nil, why4 end
    local got, why10 = hold(store, box, number, all)
    if got == nil then return nil, why10 end
    if got.status == 201 or got.status == 200 then
      ok, why4 = store:note({ number = number, at = at, mark = mark, pieces = names }, after, true)
      if ok == nil then return nil, why4 end
      return { saved = true }
    end
    if got.status == 409 then
      -- Another device saved since this one looked.
      now, why3 = news(store)
      if now == nil then return nil, why3 end
      return { saved = false, newer = now.newer }
    end
    if got.status == 413 then store.full = mark end
    if got.status ~= 400 then return nil, refused(store, got) end
    known, store.took = {}, {}
  end
  store.wait = Clock.monotonic_ns() + Clock.hours(1)
  return nil, Failure.new("the store loses what it is sent")
end

--- Puts the database of `there` in the file `path`, but for where what is here was told to go on since there were `stays`.
local function fetched(store: Store, key: string, there: Save, path: string, stays: integer): (true) | (nil, Failure)
  if there.size > MOST or #there.pieces * PIECE - there.size >= PIECE then
    return nil, Failure.mismatch("what the store gave is not what was saved")
  end
  local box = desk_of(key)
  local opened, why = Fs.open_write(path, 0x180)
  if opened == nil then return nil, why end
  local file <close> = opened
  local size = 0
  for _, name in ipairs(there.pieces) do
    if store.stays ~= stays then return nil, Failure.cancelled("what is here goes on") end
    local got, why2 = store:ask(box, "GET", "/piece/" .. name, "")
    if got == nil then return nil, why2 end
    if got.status ~= 200 then return nil, refused(store, got) end
    if Hash.hex_sha256(got.body) ~= name then
      return nil, Failure.mismatch("what the store gave is not what was saved")
    end
    local body, why3 = unseal(key, "piece", "", got.body, PIECE)
    if body == nil then return nil, why3 end
    local ok, why4 = file:write(body)
    if ok == nil then return nil, why4 end
    size = size + #body
  end
  if size ~= there.size then
    return nil, Failure.mismatch("what the store gave is not what was saved")
  end
  return true
end

--- How a save is brought together with what is here: whether this device does not know what both had in common, whether the save goes on, what the
--- folder is called for what does not, and how often what is here was told to go on as this began.
local record Taking
  apart: boolean
  theirs: boolean
  folder: string
  stays: integer
end

--- What the person is told of what was put aside, "" for nothing.
local function told(aside: Carry.Aside): string
  local out: mut {string} = {}
  if #aside.paths > 0 then
    out[1] = (if #aside.paths == 1 then "1 file" else tostring(#aside.paths) .. " files" end) .. " of the desktop that gave way: " .. aside.folder .. "\n"
  end
  for _, id in ipairs(aside.services) do
    out[#out + 1] = "The devices had different keys for " .. id .. ": `cosmic desktop store key " .. id .. "` changes to the other one.\n"
  end
  return table.concat(out)
end

--- Brings the save `there` of the desktop of `key` together with what is here ([`Carry.replace`]): what went in a folder.
local function taken(store: Store, key: string, there: Save, how: Taking): (Carry.Aside) | (nil, Failure)
  local path = store.work .. "/stored.db"
  local _ <close> = removed(path)
  local ok, why = fetched(store, key, there, path, how.stays)
  if ok == nil then return nil, why end
  if store.stays ~= how.stays then
    return nil, Failure.cancelled("what is here goes on")
  end
  -- From here on nothing waits, so nobody can say so any more.
  if how.apart then
    ok, why = Carry.apart(store.keys)
    if ok == nil then return nil, why end
  end
  -- What was noted for a save whose answer was lost goes with it.
  ok, why = store.keys:write("store.tried", "")
  if ok == nil then return nil, why end
  ok, why = Carry.note(store.keys, path)
  if ok == nil then return nil, why end
  local aside, why2 = Carry.replace(store.keys, store.files, store.dir, path, { theirs = how.theirs, folder = how.folder, done = function(aside: Carry.Aside): (true) | (nil, Failure)
    -- What the person was not told yet stays.
    return store.keys:write("store.said", store:kept("store.said") .. told(aside))
  end })
  if aside == nil then return nil, why2 end
  -- What only this device had is a change to save; and where this one goes on, so is all of it.
  local mark, why3 = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why3 end
  ok, why = store:note({ number = there.number, at = Clock.now_ns() // 1000000, mark = if aside.same then mark else "" end, pieces = there.pieces }, there.after, true)
  if ok == nil then return nil, why end
  return aside
end

--- Deletes the box of the desktop of `key`, with the doors that this device knows, and forgets it here.
local function finish(store: Store, key: string): (true) | (nil, Failure)
  local boxes: mut {Box} = {}
  for name in store:kept("store.doors"):gmatch("%x+") do
    local door = Codec.unhex(name)
    if door ~= nil then boxes[#boxes + 1] = box_of(derived(door, "the name of a door")) end
  end
  -- The desktop last: once it is gone, a device forgets the doors.
  boxes[#boxes + 1] = desk_of(key)
  for _, box in ipairs(boxes) do
    local got, why = store:ask(box, "DELETE", "", "")
    if got == nil then return nil, why end
    if got.status ~= 200 and got.status ~= 404 and got.status ~= 410 then
      return nil, refused(store, got)
    end
  end
  return forgotten(store)
end

--- Waits until nothing else reads or writes the desktop of `store`: what lets the next one go on when it ends.
local function alone(store: Store): (Defer) | (nil, Failure)
  local held, why = store.turn:acquire()
  if held == nil then return nil, why end
  return Defer.new(function() store.turn:release() end)
end

--- What the server answers this desktop, which is stored.
local function asked(store: Store, method: string, path: string, body: string): (string) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil or not store:on() then
    return nil, Failure.new("this desktop is not stored: `cosmic desktop store on` begins")
  end
  local got, why = store:ask(desk_of(key), method, path, body)
  if got == nil then return nil, why end
  if got.status ~= 200 and got.status ~= 201 then return nil, refused(store, got) end
  return got.body
end

--- What it answers about invites, where this desktop is the owner's.
local function managed(store: Store, method: string, path: string, body: string): ({string: Json.Value}) | (nil, Failure)
  local got, why = asked(store, method, path, body)
  if got == nil then return nil, why end
  return object(got)
end

--- The invite that `said` tells of, at the server's time `now`.
local function invite_of(said: {string: Json.Value}, now: integer): Invite
  local desk = Json.object_of(said["desk"])
  local at = if desk ~= nil then Json.integer_of(desk["at"]) else nil end
  return { name = Json.string_of(said["name"]) or "", left = (Json.integer_of(said["until"]) or 0) - now, used = said["made"] == true,
    since = if at ~= nil then now - at else nil end, size = if desk ~= nil then Json.integer_of(desk["size"]) else nil end }
end

local record Stored
  type Reply = Reply
  type Invite = Invite
  type Link = Link
  type Save = Save
  type News = News
  type Saved = Saved
  type Aside = Carry.Aside
  type Store = Store
  --- Where the server is.
  ORIGIN: string
end

Stored.ORIGIN = "https://cosmic-boxes.cosmic-as.workers.dev"

--- The stored desktop of `keys` and `files`, which lie in the directory `dir`; `work` is a directory for files that go again.
function Stored.of(keys: Home.Keys, files: Home.Files, dir: string, work: string, origin: string, send: Send): Store
  return { keys = keys, files = files, dir = dir, work = work, origin = origin, send = send, ahead = 0, turn = Poll.lock("tabos: outside its run"), took = {}, wait = 0, full = "", settling = 0, stays = 0 }
end

--- Has the passkey of `secret` open the stored desktop of `key`, which is this one.
local function hung(store: Store, secret: string, key: string): (true) | (nil, Failure)
  -- Until that is done, `cosmic desktop store` says that it is not.
  local ok, why = store.keys:write("store.due", "yes")
  if ok == nil then return nil, why end
  ok, why = hang(store, secret, key, store:kept("store.invite"))
  if ok == nil then return nil, why end
  -- Until then the title is that of the passkey before, which opens it still.
  return store.keys:write_all({ ["store.due"] = "", ["store.title"] = "" })
end

--- The key of the desktop, once its box is made with `invite`: nothing is in it yet.
local function prepared(store: Store, invite: string): (string) | (nil, Failure)
  if store:on() then return nil, Failure.new("this desktop is stored already") end
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil or #key ~= 32 then
    local random, why = Rand.entropy(32)
    if random == nil then return nil, why end
    key = random
    local ok, why2 = Carry.apart(store.keys)
    if ok == nil then return nil, why2 end
    ok, why2 = store.keys:write_all({ ["store.key"] = Codec.hex(random), ["store.last"] = "", ["store.tried"] = "" })
    if ok == nil then return nil, why2 end
  end
  local there, why4 = store:ask(desk_of(key), "GET", "", "")
  if there == nil then return nil, why4 end
  -- The invite that made it makes its doors too, whichever is given now.
  if there.status == 200 and store:kept("store.invite") ~= "" then return key end
  local ok, why3 = store.keys:write("store.invite", invite)
  if ok == nil then return nil, why3 end
  ok, why3 = made(store, desk_of(key), "desk", invite)
  if ok == nil then return nil, why3 end
  return key
end

--- Whether `invite` lets this device store its desktop: true, or why not.
function Stored.prepare(store: Store, invite: string): (true) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key, why = prepared(store, invite)
  if key == nil then return nil, why end
  return true
end

--- Stores this desktop: the passkey of `secret` opens it on every device. An `invite` makes its boxes. Where this was cut off, doing it
--- again goes on.
function Stored.begin(store: Store, invite: string, secret: string): (true) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key, why = prepared(store, invite)
  if key == nil then return nil, why end
  -- The first save has the id, so that each device has the same.
  local id, why9 = Carry.id(store.keys)
  if id == nil then return nil, why9 end
  local found, why3 = doors(store, secret)
  if found == nil then return nil, why3 end
  local door = found.door
  if door ~= nil and door.key ~= key then
    -- One to a desktop that another device deleted, or that the server lost, goes.
    local there, why6 = store:ask(desk_of(door.key), "GET", "", "")
    if there == nil then return nil, why6 end
    if there.status ~= 410 and there.status ~= 404 then
      local ended, why8 = finish(store, key)
      if ended == nil then return nil, why8 end
      return nil, Failure.new("this passkey has a stored desktop already: `cosmic desktop store open` says how to open it")
    end
    local gone, why7 = store:ask(door.box, "DELETE", "", "")
    if gone == nil then return nil, why7 end
    if gone.status ~= 200 then return nil, refused(store, gone) end
  end
  local saved, why5 = save(store, true)
  if saved == nil then return nil, why5 end
  if not saved.saved then return nil, Failure.new("another device saved this desktop meanwhile") end
  -- The door last: what it opens is there. From then on another device may have it, so this one keeps it from now.
  local ok, why4 = store.keys:write_all({ ["store.on"] = "yes", ["store.due"] = "yes" })
  if ok == nil then return nil, why4 end
  return hung(store, secret, key)
end

--- Gives another passkey, that of `secret`, a door to the desktop that is stored.
function Stored.door(store: Store, secret: string): (true) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil or not store:on() then return nil, Failure.new("this desktop is not stored") end
  return hung(store, secret, key)
end

--- Why a passkey opens nothing: a keeper may hold several for this page.
local NO_DOOR <const> = "no stored desktop opens with this passkey. On a device that has yours, `cosmic desktop store` says what its passkey is called"

--- Keeps the title of the passkey that was the last to get a door here, or to open one: what its keeper lists it as. One that the
--- page did not make is none.
function Stored.called(store: Store, title: string): (true) | (nil, Failure)
  local ours = title:find("^cosmic %w+, %d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d, %a+$") ~= nil
  return store.keys:write("store.title", if ours then title else "" end)
end

--- The newest save of the desktop that the passkey of `secret` opens.
function Stored.find(store: Store, secret: string): (Save) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  if store:on() then
    return nil, Failure.new("this desktop is stored already, and follows your other devices")
  end
  local found, why = doors(store, secret)
  if found == nil then return nil, why end
  local door = found.door
  if door == nil then return nil, Failure.new(NO_DOOR) end
  local there, why2 = newest(store, door.key)
  if there == nil then return nil, why2 end
  if there == false then return nil, Failure.new(NO_DOOR) end
  return there
end

--- Has the desktop that the passkey of `secret` opens go on here, and `folder` keep the files that only this device had, which it returns.
function Stored.open(store: Store, secret: string, folder: string): (Carry.Aside) | (nil, Failure)
  local stays = store.stays
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  if store:on() then return nil, Failure.new("this desktop is stored already") end
  local found, why = doors(store, secret)
  if found == nil then return nil, why end
  local door = found.door
  if door == nil then return nil, Failure.new(NO_DOOR) end
  local there, why2 = newest(store, door.key)
  if there == nil then return nil, why2 end
  if there == false then return nil, Failure.new(NO_DOOR) end
  -- One that this device began to store and did not finish goes.
  local began = Codec.unhex(store:kept("store.key"))
  if began ~= nil and #began == 32 and began ~= door.key then
    local ended, why5 = finish(store, began)
    if ended == nil then return nil, why5 end
  end
  local ok, why3 = store.keys:write_all({ ["store.last"] = "", ["store.tried"] = "" })
  if ok == nil then return nil, why3 end
  local aside, why4 = taken(store, door.key, there, { apart = true, theirs = true, folder = folder, stays = stays })
  if aside == nil then return nil, why4 end
  ok, why3 = store.keys:write_all({ ["store.key"] = Codec.hex(door.key), ["store.doors"] = Codec.hex(found.key) .. "\n", ["store.invite"] = door.invite, ["store.title"] = "", ["store.on"] = "yes" })
  if ok == nil then return nil, why3 end
  return aside
end

--- What the server answers to a request that the stored desktop signs, at `path` behind its name.
function Stored.asked(store: Store, method: string, path: string, body: string): (string) | (nil, Failure)
  return asked(store, method, path, body)
end

--- `size` bytes for the use `what`, the same on each device that has this stored desktop.
function Stored.derive(store: Store, what: string, size: integer): (string) | (nil, Failure)
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil or #key ~= 32 then return nil, Failure.new("this desktop is not stored") end
  return Hash.hkdf("sha256", key, "", VERSION .. ": " .. what, size)
end

--- `ms` milliseconds in words.
function Stored.long(ms: integer): string
  local count, what = ms // 60000, "minute"
  if count >= 2880 then
    count, what = count // 1440, "day"
  elseif count >= 120 then
    count, what = count // 60, "hour"
  end
  return if count < 1 then "less than a minute" else tostring(count) .. " " .. what .. (if count == 1 then "" else "s" end) end
end

--- What the server answers where a key of its own signs, which comes from `seed`: for who has no stored desktop.
function Stored.signed(store: Store, seed: string, method: string, path: string, body: string): (string) | (nil, Failure)
  local got, why = store:ask(box_of(derived(seed, "the name of who asks")), method, path, body)
  if got == nil then return nil, why end
  if got.status ~= 200 and got.status ~= 201 then return nil, refused(store, got) end
  return got.body
end

--- Whether an invite may have that `name`.
function Stored.may_name(name: string): boolean
  return #name <= 40 and name:find("^[a-z0-9][a-z0-9-]*$") ~= nil
end

--- The bytes that the code of a wish comes from.
function Stored.wished(seed: string): string
  return derived(seed, "the code of who asks")
end

--- The code of an invite that the random `bytes` stand for.
function Stored.code_of(bytes: string): string
  local code = bytes:sub(1, CODE):gsub(".", function(one: string): string
    local at = one:byte()! % #LETTERS + 1
    return LETTERS:sub(at, at)
  end)
  return code
end

--- Makes an invite by `name`, or another in the place of one that holds nothing.
function Stored.invite(store: Store, name: string): (Link) | (nil, Failure)
  local random, why = Rand.entropy(CODE)
  if random == nil then return nil, why end
  local code = Stored.code_of(random)
  local body, why2 = Json.encode({ hash = Hash.hex_sha256(code) })
  if body == nil then return nil, why2 end
  local got, why3 = managed(store, "PUT", "/invite/" .. name, body)
  if got == nil then return nil, why3 end
  return { code = code, replaced = got["replaced"] == true }
end

--- The invite by `name`.
function Stored.invited(store: Store, name: string): (Invite) | (nil, Failure)
  local got, why = managed(store, "GET", "/invite/" .. name, "")
  if got == nil then return nil, why end
  return invite_of(got, Json.integer_of(got["now"]) or 0)
end

--- All invites, by name.
function Stored.invites(store: Store): ({Invite}) | (nil, Failure)
  local all: mut {Invite} = {}
  local path = "/invites"
  while true do
    local got, why = managed(store, "GET", path, "")
    if got == nil then return nil, why end
    local before = #all
    for _, one in ipairs(Json.array_of(got["invites"]) or {}) do
      all[#all + 1] = invite_of(Json.object_of(one) or {}, Json.integer_of(got["now"]) or 0)
    end
    if got["more"] ~= true or #all == before then return all end
    path = "/invites/" .. all[#all]!.name
  end
end

--- Ends the invite by `name`, and deletes the desktop that it stored.
function Stored.drop(store: Store, name: string): (true) | (nil, Failure)
  local got, why = managed(store, "DELETE", "/invite/" .. name, "")
  if got == nil then return nil, why end
  return true
end

--- Whether another device saved since this one did.
function Stored.look(store: Store): (News) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  return news(store)
end

--- Saves what changed; or all of it, `always`: whether it was saved, or the save of another device that is in the way.
function Stored.save(store: Store, always: boolean): (Saved) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  return save(store, always)
end

--- Ends that two devices saved apart: `theirs` goes on, or what is here, and `folder` keeps the files that only the other had, which it returns.
--- Where another device saved nothing, it does nothing.
function Stored.settle(store: Store, theirs: boolean, folder: string): (Carry.Aside) | (nil, Failure)
  local stays = store.stays
  store.settling = store.settling + 1
  local _ <close> = Defer.new(function() store.settling = store.settling - 1 end)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local found, why = news(store)
  if found == nil then return nil, why end
  local newer = found.newer
  if newer == nil then return { folder = "", paths = {}, services = {}, same = false } end
  return taken(store, key, newer, { apart = found.apart, theirs = theirs, folder = folder, stays = stays })
end

--- Has what is here go on: each [`Stored.settle`] that changed nothing yet ends so. It returns whether there was one.
function Stored.stay(store: Store): boolean
  store.stays = store.stays + 1
  return store.settling > 0
end

--- Notes that the passkey that locks this desktop is about to be another, which does not open the stored one yet: [`Stored.door`] ends that.
function Stored.due(store: Store): (true) | (nil, Failure)
  return store.keys:write("store.due", "yes")
end

--- What the person is to be told of what the last [`Stored.settle`] or [`Stored.open`] put aside, "" for nothing: once, but where `again`.
function Stored.said(store: Store, again: boolean): (string) | (nil, Failure)
  local said = store:kept("store.said")
  if said ~= "" and not again then
    local ok, why = store.keys:write("store.said", "")
    if ok == nil then return nil, why end
  end
  return said
end

--- Deletes the desktop at the server, with the doors that this device knows, and forgets it here. What is here stays.
function Stored.finish(store: Store): (true) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil or #key ~= 32 then return nil, Failure.new("this desktop is not stored") end
  return finish(store, key)
end

return Stored
