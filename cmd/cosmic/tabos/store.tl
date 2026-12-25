--- Keeps the desktop, sealed, at a server that can open none of it (desktop/store), and brings it to another device.
---
--- A random key stands for the desktop. What signs for its box at the server and what seals its pieces are derived from it. A
--- second box, the door, holds that key, sealed by what a passkey alone gives; and the door's name comes from that too, so another
--- device with the passkey needs nothing else.
---
--- The desktop goes as one database in pieces. Each piece is sealed by itself, and the same bytes give the same sealed piece, so a
--- save sends what changed. The first piece lists the others and is bound to the box and to the number of the save: the server can
--- give an old save under no new number, and a device takes none that is older than what it has seen.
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
end

--- How the server stands beside this device.
local record News
  --- The save that another device made after the last one that this one has seen, or nil.
  newer?: Save
  --- Whether something changed here since then.
  changed: boolean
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
--- How much sooner the clock of another device may be than this one's.
local SKEW_MS <const> = 300000

--- The object that `text` is, empty where it is none.
local function object(text: string): {string: Json.Value}
  local held, _ = Json.decode_object(text)
  return held or {}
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

  --- What `last` is from now on.
  function noted(self, number: integer, at: integer, mark: string, pieces: {string}): (string) | (nil, Failure)
    local list: mut {Json.Value} = {}
    for i, name in ipairs(pieces) do
      list[i] = name
    end
    return Json.encode({ number = number, at = at, mark = mark, pieces = Json.array(list) })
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
  return store.keys.db:run("DELETE FROM keep WHERE name LIKE 'store.%'")
end

--- Why the server did not do what it was asked. A desktop that was deleted there goes on here, stored no more.
local function refused(store: Store, reply: Reply): Failure
  if reply.status == 410 then
    local _, _ = forgotten(store)
    return Failure.new("the stored desktop was deleted: this one goes on, and is not stored")
  end
  local said = Json.string_of(object(reply.body)["why"])
  return Failure.new("the store refused: " .. (if said ~= nil then (said:gsub("%c", " ")) else "status " .. tostring(reply.status) end))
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
  return { number = number, at = Json.integer_of(list["at"]) or 0, size = Json.integer_of(list["size"]) or 0, pieces = pieces }
end

--- What stands for the pieces of a save.
local function digest(pieces: {string}): string
  return Hash.hex_sha256(table.concat(pieces, " "))
end

--- Whether `there` is what this device saved, or a save of its own whose answer was lost: then it is the last one from now on.
local function own(store: Store, there: Save): (boolean) | (nil, Failure)
  local _, _, mark, pieces = store:last()
  local again = digest(there.pieces) == digest(pieces)
  if not again and digest(there.pieces) ~= store:kept("store.tried") then return false end
  local last, why = store:noted(there.number, there.at, if again then mark else "" end, there.pieces)
  if last == nil then return nil, why end
  local ok, why2 = store.keys:write_all({ ["store.last"] = last, ["store.tried"] = "" })
  if ok == nil then return nil, why2 end
  return true
end

--- What the server has that this device has not seen.
local function news(store: Store): (News) | (nil, Failure)
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local mark, why = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why end
  local number, _, was = store:last()
  local save, why2 = newest(store, key)
  if save == nil then return nil, why2 end
  local changed = mark ~= was
  if save == false then
    if number > 0 then return nil, Failure.mismatch("the store has lost what this device saved") end
    return { changed = changed, newer = nil }
  end
  if save.number < number then
    return nil, Failure.mismatch("the store gives an older desktop than this device has seen: nothing was taken from it")
  end
  if save.number == number then return { changed = changed, newer = nil } end
  local mine, why3 = own(store, save)
  if mine == nil then return nil, why3 end
  if mine then return { changed = changed, newer = nil } end
  return { changed = changed, newer = save }
end

--- Sends the database in the file `path` to `box`, but for the pieces that the server has, `known`, which it adds to: the names of all.
local function sent(store: Store, key: string, box: Box, path: string, known: mut {string: boolean}): ({string}) | (nil, Failure)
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
    if known[name] == nil then
      local took, why4 = put(store, box, sealed)
      if took == nil then return nil, why4 end
      known[name] = true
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
  local number, _, was, before = store:last()
  if mark == was and not always then return { saved = false } end
  -- The answer to the last save was lost: whether it was held is to know first.
  if store:kept("store.tried") ~= "" then
    local there, why3 = newest(store, key)
    if there == nil then return nil, why3 end
    if there ~= false and there.number > number then
      local mine, why4 = own(store, there)
      if mine == nil then return nil, why4 end
      if not mine then return { saved = false, newer = there } end
      number, before = there.number, there.pieces
    end
  end
  local path = store.work .. "/stored.db"
  local _ <close> = removed(path)
  local size, why2 = Carry.gather(store.dir, path)
  if size == nil then return nil, why2 end
  local at = Clock.now_ns() // 1000000
  -- What the server still has is not sent again, but for once where it says that a piece is not there.
  local known: mut {string: boolean} = {}
  for _, name in ipairs(before) do
    known[name] = true
  end
  for _ = 1, 3 do
    local names, why3 = sent(store, key, box, path, known)
    if names == nil then return nil, why3 end
    local list: mut {Json.Value} = {}
    for i, name in ipairs(names) do
      list[i] = name
    end
    local text, why7 = Json.encode({ at = at, size = size, pieces = Json.array(list) })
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
    local tried, why13 = store.keys:write("store.tried", digest(names))
    if tried == nil then return nil, why13 end
    local got, why10 = hold(store, box, number + 1, all)
    if got == nil then return nil, why10 end
    if got.status == 201 or got.status == 200 then
      local last, why11 = store:noted(number + 1, at, mark, names)
      if last == nil then return nil, why11 end
      local ok, why12 = store.keys:write_all({ ["store.last"] = last, ["store.tried"] = "" })
      if ok == nil then return nil, why12 end
      return { saved = true }
    end
    if got.status == 409 then
      local there, why11 = newest(store, key)
      if there == nil then return nil, why11 end
      if there == false or there.number <= number then
        return nil, Failure.mismatch("the store has lost what this device saved")
      end
      local mine, why12 = own(store, there)
      if mine == nil then return nil, why12 end
      if not mine then return { saved = false, newer = there } end
      number = there.number
      -- It dropped what it was sent and did not hold.
      known = {}
      for _, name in ipairs(there.pieces) do
        known[name] = true
      end
      continue
    end
    if got.status ~= 400 then return nil, refused(store, got) end
    known = {}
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

--- Brings the save `there` of the desktop of `key` together with what is here ([`Carry.replace`]): the files that went in `folder`.
local function taken(store: Store, key: string, there: Save, theirs: boolean, folder: string): ({string}) | (nil, Failure)
  local path = store.work .. "/stored.db"
  local _ <close> = removed(path)
  local ok, why = fetched(store, key, there, path)
  if ok == nil then return nil, why end
  local _, at = store:last()
  local aside, why2 = Carry.replace(store.keys, store.files, path, { theirs = theirs, folder = folder, since = if theirs then at else at - SKEW_MS end })
  if aside == nil then return nil, why2 end
  -- What went in the folder is a change to save; and where this one goes on, so is all of it.
  local mark, why3 = Carry.mark(store.keys, store.files)
  if mark == nil then return nil, why3 end
  local last, why4 = store:noted(there.number, Clock.now_ns() // 1000000, if theirs and #aside == 0 then mark else "" end, there.pieces)
  if last == nil then return nil, why4 end
  local noted, why5 = store.keys:write_all({ ["store.last"] = last, ["store.tried"] = "" })
  if noted == nil then return nil, why5 end
  return aside
end

local record Stored
  type Reply = Reply
  type Save = Save
  type News = News
  type Saved = Saved
  type Store = Store
  --- Where the server is.
  ORIGIN: string
end

Stored.ORIGIN = "https://cosmic-store.cosmic-as.workers.dev"

--- The stored desktop of `keys` and `files`, which lie in the directory `dir`; `work` is a directory for files that go again.
function Stored.of(keys: Home.Keys, files: Home.Files, dir: string, work: string, origin: string, send: Send): Store
  return { keys = keys, files = files, dir = dir, work = work, origin = origin, send = send, ahead = 0, turn = Poll.lock("tabos: outside its run") }
end

--- Waits until nothing else reads or writes the desktop of `store`: what lets the next one go on when it ends.
local function alone(store: Store): (Defer) | (nil, Failure)
  local held, why = store.turn:acquire()
  if held == nil then return nil, why end
  return Defer.new(function() store.turn:release() end)
end

--- Stores this desktop: the passkey of `secret` opens it on every device. An `invite` makes its boxes. Where this was cut off, doing it
--- again goes on.
function Stored.begin(store: Store, invite: string, secret: string): (true) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  if store:on() then return nil, Failure.new("this desktop is stored already") end
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil or #key ~= 32 then
    local random, why = Rand.entropy(32)
    if random == nil then return nil, why end
    key = random
    local ok, why2 = store.keys:write_all({ ["store.key"] = Codec.hex(random), ["store.last"] = "", ["store.tried"] = "" })
    if ok == nil then return nil, why2 end
  end
  local found, why3 = doors(store, secret)
  if found == nil then return nil, why3 end
  local door = found.door
  if door ~= nil and door.key ~= key then
    -- One to a desktop that another device deleted goes.
    local there, why6 = store:ask(desk_of(door.key), "GET", "", "")
    if there == nil then return nil, why6 end
    if there.status ~= 410 then
      return nil, Failure.new("this passkey has a stored desktop already: `cosmic store open` brings it here")
    end
    local gone, why7 = store:ask(door.box, "DELETE", "", "")
    if gone == nil then return nil, why7 end
    if gone.status ~= 200 then return nil, refused(store, gone) end
  end
  local ok, why4 = made(store, desk_of(key), "desk", invite)
  if ok == nil then return nil, why4 end
  local saved, why5 = save(store, true)
  if saved == nil then return nil, why5 end
  if not saved.saved then return nil, Failure.new("another device saved this desktop meanwhile") end
  -- The door last: what it opens is there.
  ok, why4 = hang(store, secret, key, invite)
  if ok == nil then return nil, why4 end
  return store.keys:write_all({ ["store.on"] = "yes", ["store.invite"] = invite })
end

--- Gives another passkey, that of `secret`, a door to the desktop that is stored.
function Stored.door(store: Store, secret: string): (true) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil or not store:on() then return nil, Failure.new("this desktop is not stored") end
  return hang(store, secret, key, store:kept("store.invite"))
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
function Stored.open(store: Store, secret: string, folder: string): ({string}) | (nil, Failure)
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
  local ok, why3 = store.keys:write_all({ ["store.last"] = "", ["store.tried"] = "" })
  if ok == nil then return nil, why3 end
  local aside, why4 = taken(store, door.key, there, true, folder)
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
function Stored.settle(store: Store, theirs: boolean, folder: string): ({string}) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local found, why = news(store)
  if found == nil then return nil, why end
  local newer = found.newer
  if newer == nil then return {} end
  return taken(store, key, newer, theirs, folder)
end

--- Deletes the desktop at the server, with the doors that this device knows, and forgets it here. What is here stays.
function Stored.finish(store: Store): (true) | (nil, Failure)
  local turn, busy = alone(store)
  if turn == nil then return nil, busy end
  local _ <close> = turn
  local key = Codec.unhex(store:kept("store.key"))
  if key == nil then return nil, Failure.new("this desktop is not stored") end
  local boxes: mut {Box} = { desk_of(key) }
  for name in store:kept("store.doors"):gmatch("%x+") do
    local door = Codec.unhex(name)
    if door ~= nil then boxes[#boxes + 1] = box_of(derived(door, "the name of a door")) end
  end
  for _, box in ipairs(boxes) do
    local got, why = store:ask(box, "DELETE", "", "")
    if got == nil then return nil, why end
    if got.status ~= 200 and got.status ~= 404 and got.status ~= 410 then
      return nil, refused(store, got)
    end
  end
  return forgotten(store)
end

return Stored
