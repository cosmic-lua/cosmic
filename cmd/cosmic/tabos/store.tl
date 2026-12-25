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
  --- What stands for the saves before it, the newest first ([`digest`]).
  after: {string}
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

local VERSION <const> = "cosmic store 1"
--- The bytes of the database in a piece: sealed, and where zstd gains nothing, it is still no more than the 1 MiB that the server takes.
local PIECE <const> = 250 * 4096
--- What a piece unpacks to at most, and the most bytes that all of them do.
local LIST_MOST <const>, MOST <const> = 1 << 20, 1 << 28
--- The doors that one passkey may have had: the server never opens one again that was deleted.
local DOORS_MOST <const> = 20
--- How many saves one names that it follows, and how much of the digest of each: a device that was away for more of them asks the person.
local AFTER_MOST <const>, AFTER_LENGTH <const> = 2000, 16

--- The object that `text` is, empty where it is none.
local function object(text: string): {string: Json.Value}
  local held, _ = Json.decode_object(text)
  return held or {}
end

--- What stands for the pieces of a save.
local function digest(pieces: {string}): string
  return Hash.hex_sha256(table.concat(pieces, " "))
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
  --- Whether a [`Stored.settle`] is on its way, and nothing here changed by it yet.
  mut settling: boolean
  --- Whether the person goes on with what is here, and what comes is too late.
  mut stay: boolean

  --- A string that the store holds by `name`, "" for none.
  function kept(self, name: string): string
    local held = self.keys:read(name)
    return if held is string then held else "" end
  end

  --- Whether this device keeps its desktop at the server.
  function on(self): boolean
    return self:kept("store.on") ~= ""
  end

  --- What came with the last save that this device made or took.
  function last(self): (integer, integer, string, {string})
    local held = object(self:kept("store.last"))
    local pieces: mut {string} = {}
    for i, name in ipairs(Json.array_of(held["pieces"]) or {}) do
      pieces[i] = Json.string_of(name) or ""
    end
    return Json.integer_of(held["number"]) or 0, Json.integer_of(held["at"]) or 0, Json.string_of(held["mark"]) or "", pieces
  end

  --- Has the save `number` be the last one from now on. `new` is whether its files and keys are those that were noted ([`Carry.note`]).
  function note(self, number: integer, at: integer, mark: string, pieces: {string}, new: boolean): (true) | (nil, Failure)
    local list: mut {Json.Value} = {}
    for i, name in ipairs(pieces) do
      list[i] = name
    end
    local last, why = Json.encode({ number = number, at = at, mark = mark, pieces = Json.array(list) })
    if last == nil then return nil, why end
    self.took = {}
    -- Those before it, for the saves to come.
    local was, _, _, before = self:last()
    local after = if number == 0 then "" elseif was == 0 then self:kept("store.after") else digest(before):sub(1, AFTER_LENGTH) .. " " .. self:kept("store.after") end
    return self.keys.db:transact(function(): (true) | (nil, Failure)
      for name, value in pairs({ ["store.last"] = last, ["store.tried"] = "", ["store.after"] = after:sub(1, AFTER_MOST * (AFTER_LENGTH + 1)) }) do
        local ok, why2 = self.keys:write(name, value)
        if ok == nil then return nil, why2 end
      end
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

--- Forgets here that the desktop is stored.
local function forgotten(store: Store): (true) | (nil, Failure)
  local ok, why = Carry.apart(store.keys)
  if ok == nil then return nil, why end
  return store.keys.db:run("DELETE FROM keep WHERE name LIKE 'store.%'")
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
    return nil, Failure.new("this passkey has a stored desktop already: `cosmic store open` brings it here")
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
  local after: mut {string} = {}
  for i, name in ipairs(Json.array_of(list["after"]) or {}) do
    after[i] = Json.string_of(name) or ""
  end
  return { number = number, at = Json.integer_of(list["at"]) or 0, size = Json.integer_of(list["size"]) or 0, pieces = pieces, after = after }
end

--- Whether `there` is what this device saved, or a save of its own whose answer was lost: then it is the last one from now on.
local function own(store: Store, there: Save): (boolean) | (nil, Failure)
  local _, _, mark, pieces = store:last()
  local again = digest(there.pieces) == digest(pieces)
  if not again and digest(there.pieces) ~= store:kept("store.tried") then return false end
  return store:note(there.number, there.at, if again then mark else "" end, there.pieces, not again)
end

--- What the server has that this device has not seen.
local function news(store: Store): (News) | (nil, Failure)
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local mark, why = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why end
  local number, _, was, pieces = store:last()
  local save, why2 = newest(store, key)
  if save == nil then return nil, why2 end
  local changed = mark ~= was
  if save == false then
    if number == 0 then return { changed = changed, apart = false, newer = nil } end
    -- It lost all: this device begins anew.
    local gone, why4 = Carry.apart(store.keys)
    if gone == nil then return nil, why4 end
    gone, why4 = store:note(0, 0, "", {}, false)
    if gone == nil then return nil, why4 end
    return { changed = true, apart = false, newer = nil }
  end
  if save.number == number and digest(save.pieces) == digest(pieces) then
    return { changed = changed, apart = false, newer = nil }
  end
  if save.number > number then
    local mine, why3 = own(store, save)
    if mine == nil then return nil, why3 end
    if mine then return { changed = changed, apart = false, newer = nil } end
  end
  local follows, last = false, digest(pieces):sub(1, AFTER_LENGTH)
  if save.number > number then
    for _, name in ipairs(save.after) do
      if name == last then follows = true end
    end
  end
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
  local _, _, was = store:last()
  if not always then
    if mark == was then return { saved = false } end
    if mark == store.full then return nil, Failure.new("it is larger than the store takes") end
    if Clock.monotonic_ns() < store.wait then
      return nil, Failure.new("the store takes no more for now")
    end
  end
  -- The server would take the next number also after it went back, and the answer to the last save may be lost: what it has is looked at first.
  local now, why3 = news(store)
  if now == nil then return nil, why3 end
  if now.newer ~= nil then return { saved = false, newer = now.newer } end
  local number, _, _, before = store:last()
  -- What is noted next is not what was tried then.
  local ok, why4 = store.keys:write("store.tried", "")
  if ok == nil then return nil, why4 end
  local path = store.work .. "/stored.db"
  local _ <close> = removed(path)
  local size, why2 = Carry.gather(store.dir, path)
  if size == nil then return nil, why2 end
  ok, why4 = Carry.note(store.keys, path)
  if ok == nil then return nil, why4 end
  local at = Clock.now_ns() // 1000000
  local after: mut {Json.Value} = {}
  if number > 0 then after[1] = digest(before):sub(1, AFTER_LENGTH) end
  for name in store:kept("store.after"):gmatch("%x+") do
    if #after < AFTER_MOST then after[#after + 1] = name end
  end
  -- What the server still has is not sent again, but for once where it says that a piece is not there.
  local known: mut {string: boolean} = {}
  for _, name in ipairs(before) do
    known[name] = true
  end
  for _ = 1, 2 do
    local names, why5 = sent(store, key, box, path, known)
    if names == nil then return nil, why5 end
    local list: mut {Json.Value} = {}
    for i, name in ipairs(names) do
      list[i] = name
    end
    local text, why7 = Json.encode({ at = at, size = size, pieces = Json.array(list), after = Json.array(after) })
    if text == nil then return nil, why7 end
    local sealed, why8 = seal(key, "list", box.name .. "\n" .. tostring(number + 1), text)
    if sealed == nil then return nil, why8 end
    local first, why9 = put(store, box, sealed)
    if first == nil then return nil, why9 end
    local all: mut {string} = { first }
    for _, name in ipairs(names) do
      all[#all + 1] = name
    end
    -- Its answer may be lost, and what is here may be another by the next one.
    ok, why4 = store.keys:write("store.tried", digest(names))
    if ok == nil then return nil, why4 end
    local got, why10 = hold(store, box, number + 1, all)
    if got == nil then return nil, why10 end
    if got.status == 201 or got.status == 200 then
      ok, why4 = store:note(number + 1, at, mark, names, true)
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
  return nil, Failure.new("the store loses what it is sent")
end

--- Puts the database of `there` in the file `path`.
local function fetched(store: Store, key: string, there: Save, path: string): (true) | (nil, Failure)
  if there.size > MOST or #there.pieces * PIECE - there.size >= PIECE then
    return nil, Failure.mismatch("what the store gave is not what was saved")
  end
  local box = desk_of(key)
  local opened, why = Fs.open_write(path, 0x180)
  if opened == nil then return nil, why end
  local file <close> = opened
  local size = 0
  for _, name in ipairs(there.pieces) do
    if store.stay then return nil, Failure.cancelled("what is here goes on") end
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

--- Brings the save `there` of the desktop of `key` together with what is here ([`Carry.replace`]): what went in a folder.
local function taken(store: Store, key: string, there: Save, apart: boolean, theirs: boolean, folder: string): (Carry.Aside) | (nil, Failure)
  local path = store.work .. "/stored.db"
  local _ <close> = removed(path)
  local ok, why = fetched(store, key, there, path)
  if ok == nil then return nil, why end
  if store.stay then
    return nil, Failure.cancelled("what is here goes on")
  end
  store.settling = false
  if apart then
    ok, why = Carry.apart(store.keys)
    if ok == nil then return nil, why end
  end
  -- What was noted for a save whose answer was lost goes with it.
  ok, why = store.keys:write("store.tried", "")
  if ok == nil then return nil, why end
  ok, why = Carry.note(store.keys, path)
  if ok == nil then return nil, why end
  local aside, why2 = Carry.replace(store.keys, store.files, store.dir, path, { theirs = theirs, folder = folder })
  if aside == nil then return nil, why2 end
  -- What `there` follows comes with it.
  ok, why = store.keys:write_all({ ["store.after"] = table.concat(there.after, " "), ["store.last"] = "" })
  if ok == nil then return nil, why end
  -- What only this device had is a change to save; and where this one goes on, so is all of it.
  local mark, why3 = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why3 end
  ok, why = store:note(there.number, Clock.now_ns() // 1000000, if aside.same then mark else "" end, there.pieces, true)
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

local record Stored
  type Reply = Reply
  type Save = Save
  type News = News
  type Saved = Saved
  type Aside = Carry.Aside
  type Store = Store
  --- Where the server is.
  ORIGIN: string
end

Stored.ORIGIN = "https://cosmic-store.cosmic-as.workers.dev"

--- The stored desktop of `keys` and `files`, which lie in the directory `dir`; `work` is a directory for files that go again.
function Stored.of(keys: Home.Keys, files: Home.Files, dir: string, work: string, origin: string, send: Send): Store
  return { keys = keys, files = files, dir = dir, work = work, origin = origin, send = send, ahead = 0, turn = Poll.lock("tabos: outside its run"), took = {}, wait = 0, full = "", settling = false, stay = false }
end

--- Waits until nothing else reads or writes the desktop of `store`: what lets the next one go on when it ends.
local function alone(store: Store): (Defer) | (nil, Failure)
  local held, why = store.turn:acquire()
  if held == nil then return nil, why end
  return Defer.new(function() store.turn:release() end)
end

--- Has the passkey of `secret` open the stored desktop of `key`, which is this one.
local function hung(store: Store, secret: string, key: string): (true) | (nil, Failure)
  -- Until that is done, `cosmic store` says that it is not.
  local ok, why = store.keys:write("store.due", "yes")
  if ok == nil then return nil, why end
  ok, why = hang(store, secret, key, store:kept("store.invite"))
  if ok == nil then return nil, why end
  return store.keys:write("store.due", "")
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
  local ok, why3 = made(store, desk_of(key), "desk", invite)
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
  local found, why3 = doors(store, secret)
  if found == nil then return nil, why3 end
  local door = found.door
  if door ~= nil and door.key ~= key then
    -- One to a desktop that another device deleted goes.
    local there, why6 = store:ask(desk_of(door.key), "GET", "", "")
    if there == nil then return nil, why6 end
    if there.status ~= 410 then
      local ended, why8 = finish(store, key)
      if ended == nil then return nil, why8 end
      return nil, Failure.new("this passkey has a stored desktop already: `cosmic store open` brings it here")
    end
    local gone, why7 = store:ask(door.box, "DELETE", "", "")
    if gone == nil then return nil, why7 end
    if gone.status ~= 200 then return nil, refused(store, gone) end
  end
  local saved, why5 = save(store, true)
  if saved == nil then return nil, why5 end
  if not saved.saved then return nil, Failure.new("another device saved this desktop meanwhile") end
  -- The door last: what it opens is there. From then on another device may have it, so this one keeps it from now.
  local ok, why4 = store.keys:write_all({ ["store.on"] = "yes", ["store.invite"] = invite })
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
  if door == nil then return nil, Failure.new("no stored desktop opens with this passkey") end
  local there, why2 = newest(store, door.key)
  if there == nil then return nil, why2 end
  if there == false then return nil, Failure.new("no stored desktop opens with this passkey") end
  return there
end

--- Has the desktop that the passkey of `secret` opens go on here, and `folder` keep the files that only this device had, which it returns.
function Stored.open(store: Store, secret: string, folder: string): (Carry.Aside) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  if store:on() then return nil, Failure.new("this desktop is stored already") end
  local found, why = doors(store, secret)
  if found == nil then return nil, why end
  local door = found.door
  if door == nil then return nil, Failure.new("no stored desktop opens with this passkey") end
  local there, why2 = newest(store, door.key)
  if there == nil then return nil, why2 end
  if there == false then return nil, Failure.new("no stored desktop opens with this passkey") end
  -- One that this device began to store and did not finish goes.
  local began = Codec.unhex(store:kept("store.key"))
  if began ~= nil and #began == 32 and began ~= door.key then
    local ended, why5 = finish(store, began)
    if ended == nil then return nil, why5 end
  end
  store.stay = false
  local ok, why3 = store.keys:write_all({ ["store.last"] = "", ["store.tried"] = "" })
  if ok == nil then return nil, why3 end
  local aside, why4 = taken(store, door.key, there, true, true, folder)
  if aside == nil then return nil, why4 end
  ok, why3 = store.keys:write_all({ ["store.key"] = Codec.hex(door.key), ["store.doors"] = Codec.hex(found.key) .. "\n", ["store.invite"] = door.invite, ["store.on"] = "yes" })
  if ok == nil then return nil, why3 end
  return aside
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
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  store.stay = false
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local found, why = news(store)
  if found == nil then return nil, why end
  local newer = found.newer
  if newer == nil then return { folder = "", paths = {}, same = false } end
  store.settling = true
  local aside, why2 = taken(store, key, newer, found.apart, theirs, folder)
  store.settling = false
  if aside == nil then return nil, why2 end
  return aside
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
