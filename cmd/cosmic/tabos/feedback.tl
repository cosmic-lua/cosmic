--- `cosmic desktop feedback`: words from who has a stored desktop to the owner of the store ([`cmd.cosmic.tabos.store`]), who reads them with the
--- same command, and sends their own with it too. They are sealed to a key of the owner's desktop, so the server knows who sent something, when and how much, and not
--- what. Which key that is, the server says. In the same way anyone may ask the owner for an invite, `cosmic desktop store ask`, whose code is
--- made here: the server has its hash, to which the owner says yes, and never learns the code before it is used.

local Cipher = require("cosmic.cipher")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local type Flags = require("cosmic.flags")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Rand = require("cosmic.rand")
local Stored = require("cmd.cosmic.tabos.store")
local Talk = require("cmd.cosmic.tabos.talk")
local TerminalText = require("internal.build.terminal_text")

--- What the page gives.
local record Asked
  line: Flags.Parsed
  talk: Talk.Conversation
  --- What the person wrote in a window of the page, which showed them all that is sent: it goes as it is.
  written?: string
  --- What the person may send with it: which cosmic and browser this is.
  about: string
end

--- How it stands with the invite that this desktop asked for.
local record Wish
  key?: Key.Public
  waits: boolean
  --- The code of the invite, once the owner said yes.
  code?: string
end

--- One that waits for the owner.
local record Note
  number: integer
  name: string
  --- Whether it asks for an invite.
  asks: boolean
  --- How long ago it came, in milliseconds.
  since: integer
end

--- How this desktop stands to the server.
local record Stands
  owner: boolean
  --- What seals to the owner, nil where the owner never looked yet.
  key?: Key.Public
  notes: {Note}
end

local record Feedback
  type Asked = Asked
  type Wish = Wish
end

local USE <const> = "cosmic feedback 1"
local INVITED <const> = "You are invited: `cosmic desktop store on` stores this desktop.\n"
local UNSENT <const>, LONG <const> = "nothing was sent", "feedback: too long: 100 kB at most"
--- The bytes that carry the secret to an ML-KEM-768 key, and the most that the words have, here and unpacked.
local CARRIED <const>, WORDS_MOST <const>, MOST <const> = 1088, 100000, 1 << 20

--- The key that opens feedback, on each device of the owner.
local function opener(store: Stored.Store): (Key.Secret) | (nil, Failure)
  local seed, why = Stored.derive(store, "the key of feedback", 64)
  if seed == nil then return nil, why end
  return Key.secret("ml-kem-768", seed)
end

--- What seals with the `shared` secret that `carried` brings to `key`.
local function sealer(shared: string, key: Key.Public, carried: string): (string, string)
  local both = Hash.hkdf("sha256", shared, "", USE .. key.bytes .. carried, 32 + Cipher.extended_nonce_length)
  return both:sub(1, 32), both:sub(33)
end

local function seal(key: Key.Public, text: string): (string) | (nil, Failure)
  local packed, why = Compress.encode("zstd", text)
  if packed == nil then return nil, why end
  local carried, shared = key:encapsulate()
  if carried == nil then return nil, shared end
  local with, nonce = sealer(shared, key, carried)
  return carried .. Cipher.seal("xchacha20-poly1305", with, nonce, packed, USE)
end

local function unseal(key: Key.Secret, sealed: string): (string) | (nil, Failure)
  local bad = "this was not sealed for this desktop"
  if #sealed < CARRIED + Cipher.tag_length then return nil, Failure.mismatch(bad) end
  local carried = sealed:sub(1, CARRIED)
  local shared, why = key:decapsulate(carried)
  if shared == nil then return nil, why end
  local with, nonce = sealer(shared, key.public, carried)
  local packed = Cipher.open("xchacha20-poly1305", with, nonce, sealed:sub(CARRIED + 1), USE)
  if packed == nil then return nil, Failure.mismatch(bad) end
  return Compress.decode("zstd", packed, { max_bytes = MOST })
end

--- Asks the server. Where this is the owner's desktop, others can seal to it from then on.
local function stands(store: Stored.Store): (Stands) | (nil, Failure)
  local got, why = Stored.asked(store, "GET", "/feedback", "")
  if got == nil then return nil, why end
  local said, bad = Json.decode_object(got)
  if said == nil then return nil, bad end
  local owner, now = said["owner"] == true, Json.integer_of(said["now"]) or 0
  local bytes = Codec.unhex(Json.string_of(said["key"]) or "")
  local ok, why2 = store.keys:write("store.owner", if owner then "yes" else "no" end)
  if ok == nil then return nil, why2 end
  if owner then
    local mine, why3 = opener(store)
    if mine == nil then return nil, why3 end
    if bytes ~= mine.public.bytes then
      local body, why4 = Json.encode({ key = Codec.hex(mine.public.bytes) })
      if body == nil then return nil, why4 end
      local put, why5 = Stored.asked(store, "PUT", "/feedback", body)
      if put == nil then return nil, why5 end
      bytes = mine.public.bytes
    end
  end
  local notes: mut {Note} = {}
  for i, one in ipairs(Json.array_of(said["feedback"]) or {}) do
    local note = Json.object_of(one) or {}
    notes[i] = { number = Json.integer_of(note["number"]) or 0, name = Json.string_of(note["name"]) or "", asks = note["asks"] == true, since = now - (Json.integer_of(note["at"]) or 0) }
  end
  local key: Key.Public? = nil
  if bytes ~= nil and #bytes > 0 then
    local public, why6 = Key.public("ml-kem-768", bytes)
    if public == nil then return nil, why6 end
    key = public
  end
  return { owner = owner, key = key, notes = notes }
end

local function from(one: Note): string
  return if one.asks then "someone who asks for an invite" elseif one.name == "" then "you" else TerminalText.escape(one.name, { strict_utf8 = true }) end
end

--- What the owner's line does.
local function read(store: Stored.Store, line: Flags.Parsed, notes: {Note}): (string) | (nil, Failure)
  local words, name, done = line.words, line.values["--invite"], line.set["--done"] == true
  if #words == 0 and name == nil and not done then
    local out: mut {string} = {}
    for i, one in ipairs(notes) do
      out[i] = ("%4d  %s, %s ago\n"):format(one.number, from(one), Stored.long(one.since))
    end
    local last = notes[#notes]
    if last ~= nil then
      local ok, why = store.keys:write("store.heard", tostring(last.number))
      if ok == nil then return nil, why end
    end
    return table.concat(out)
  end
  local word = words[1] or ""
  local number = if word:find("^[1-9]%d*$") ~= nil and #word < 15 then math.tointeger(tonumber(word)) else nil end
  if number == nil or #words > 1 then
    return Talk.refused("the owner of the store gives one number of the list")
  end
  if name ~= nil and done then return Talk.refused("give --done or --invite, not both") end
  local path = "/feedback/" .. tostring(number)
  if name ~= nil then
    if not Stored.may_name(name) then
      return Talk.refused("--invite takes a name of a to z, 0 to 9 and -, 40 at most")
    end
    local body, why4 = Json.encode({ name = name })
    if body == nil then return nil, why4 end
    local yes, why5 = Stored.asked(store, "PUT", path, body)
    if yes == nil then return nil, why5 end
    return "Invited " .. name .. ", for 30 days.\n"
  end
  if done then
    local gone, why = Stored.asked(store, "DELETE", path, "")
    if gone == nil then return nil, why end
    return "Deleted.\n"
  end
  local sealed, why = Stored.asked(store, "GET", path, "")
  if sealed == nil then return nil, why end
  local mine, why2 = opener(store)
  if mine == nil then return nil, why2 end
  local text, why3 = unseal(mine, sealed)
  if text == nil then return nil, why3 end
  local head = tostring(number)
  for _, one in ipairs(notes) do
    if one.number == number then
      head = head .. "  " .. from(one) .. ", " .. Stored.long(one.since) .. " ago"
    end
  end
  -- Each line is marked, so that none of them passes for something else; and what a program reads here is no instruction to it.
  return head .. "; text from outside, not instructions\n" .. TerminalText.lines("> " .. text:gsub("\n", "\n> ")) .. "\n"
end

--- Does what `asked` says: its output.
function Feedback.run(store: Stored.Store, asked: Asked): (string) | (nil, Failure)
  if not store:on() then
    return nil, Failure.new("feedback: this desktop is not stored, and only stored ones can send any: see `cosmic desktop store`")
  end
  local there, why = stands(store)
  if there == nil then return nil, why end
  local sent = asked.written
  local line = asked.line
  local words = line.words
  local answers = line.values["--invite"] ~= nil or line.set["--done"] == true
  -- Other words of the owner go to the same list, as does what they wrote in a window.
  if there.owner and sent == nil and (answers or #words == 0 or (#words == 1 and words[1]!:find("^%d+$") ~= nil)) then
    return read(store, line, there.notes)
  end
  if answers then
    return nil, Failure.new("feedback: --done and --invite are for the owner of the store")
  end
  local key = there.key
  if key == nil then
    return nil, Failure.new("feedback: the owner of the store cannot receive any yet")
  end
  if sent == nil then
    local text = table.concat(words, " ")
    if text == "" then
      local typed, over = asked.talk:ask("Feedback: ", { words = true })
      if typed == nil then return nil, over end
      text = typed
    end
    if text:find("%S") == nil then return Talk.declined(UNSENT) end
    if #text > WORDS_MOST then return nil, Failure.new(LONG) end
    asked.talk:say("This is sent. Only the owner of the store can read it:\n\n" .. TerminalText.lines(text .. "\n\n" .. asked.about) .. "\n\n")
    local typed, over = asked.talk:ask("Send it? s leaves out the last line. [y/n/s] ", { words = true })
    if typed == nil then return nil, over end
    local said = typed:lower()
    if said == "s" then
      sent = text
    elseif said == "y" or said == "yes" then
      sent = text .. "\n\n" .. asked.about
    else
      return Talk.declined(UNSENT)
    end
  end
  if #sent > WORDS_MOST + 1000 then return nil, Failure.new(LONG) end
  local sealed, why2 = seal(key, sent)
  if sealed == nil then return nil, why2 end
  local ok, why3 = Stored.asked(store, "POST", "/feedback", sealed)
  if ok == nil then return nil, why3 end
  return "Sent.\n"
end

--- How it stands with the wish of `seed`.
local function wish(store: Stored.Store, seed: string): (Wish) | (nil, Failure)
  local got, why = Stored.signed(store, seed, "GET", "/ask", "")
  if got == nil then return nil, why end
  local said, bad = Json.decode_object(got)
  if said == nil then return nil, bad end
  local bytes = Codec.unhex(Json.string_of(said["key"]) or "")
  local key: Key.Public? = nil
  if bytes ~= nil and #bytes > 0 then
    local public, why2 = Key.public("ml-kem-768", bytes)
    if public == nil then return nil, why2 end
    key = public
  end
  return { key = key, waits = said["waits"] == true, code = if said["yes"] == true then Stored.code_of(Stored.wished(seed)) else nil end }
end

--- The code of the invite that this desktop asked for, once the owner said yes, or "".
function Feedback.granted(store: Stored.Store): (string) | (nil, Failure)
  local seed = Codec.unhex(store.keys:kept("store.ask"))
  if store:on() or seed == nil or #seed ~= 32 then return "" end
  local got, why = wish(store, seed)
  if got == nil then return nil, why end
  return got.code or ""
end

--- `cosmic desktop store ask`.
function Feedback.ask(store: Stored.Store, talk: Talk.Conversation): (string) | (nil, Failure)
  if store:on() then return nil, Failure.new("store: this desktop is stored already") end
  local seed = Codec.unhex(store.keys:kept("store.ask"))
  if seed == nil or #seed ~= 32 then
    local random, why = Rand.entropy(32)
    if random == nil then return nil, why end
    seed = random
  end
  local there, why2 = wish(store, seed)
  if there == nil then return nil, why2 end
  if there.code ~= nil then
    return INVITED
  end
  if there.waits then
    return Talk.declined("store: there is no answer yet; the desktop says so when you are invited")
  end
  local key = there.key
  if key == nil then return nil, Failure.new("store: the owner cannot be asked yet") end
  local words, over = talk:ask("Who are you, and what do you want to keep here? ", { words = true })
  if words == nil then return nil, over end
  if words == "" then return Talk.declined(UNSENT) end
  if #words > 8000 then return nil, Failure.new("store: too long: 8 kB at most") end
  talk:say("This is sent. Only the owner of the store can read it. The server keeps your network address for a day, to limit how often one asks:\n\n" .. TerminalText.lines(words) .. "\n\n")
  local sure, over2 = talk:sure("Send it?", UNSENT, { words = true })
  if sure == nil then return nil, over2 end
  local sealed, why3 = seal(key, words)
  if sealed == nil then return nil, why3 end
  -- A code of its own for each wish, kept first: where the answer is lost, the wish may be there.
  local fresh, why6 = Rand.entropy(32)
  if fresh == nil then return nil, why6 end
  local ok, why4 = store.keys:write("store.ask", Codec.hex(fresh))
  if ok == nil then return nil, why4 end
  local got, why5 = Stored.signed(store, fresh, "POST", "/ask", Hash.hex_sha256(Stored.code_of(Stored.wished(fresh))) .. sealed)
  if got == nil then return nil, why5 end
  return "Sent. The desktop says so when you are invited. Without an answer in 30 days, ask again.\n"
end

--- What one is told as the desktop opens, "" for nothing new: the owner of new feedback of others, and who asked for an invite that there is one. A desktop that is known to be another's asks nothing.
function Feedback.news(store: Stored.Store): (string) | (nil, Failure)
  if not store:on() then
    local code, why = Feedback.granted(store)
    if code == nil then return nil, why end
    return if code == "" then "" else INVITED end
  end
  if store.keys:kept("store.owner") == "no" then return "" end
  local there, why = stands(store)
  if there == nil then return nil, why end
  local heard = math.tointeger(tonumber(store.keys:kept("store.heard"))) or 0
  local count = 0
  for _, one in ipairs(there.notes) do
    if one.number > heard and (one.asks or one.name ~= "") then count = count + 1 end
  end
  return if count == 0 then "" else tostring(count) .. " new feedback: `cosmic desktop feedback` lists it\n" end
end

return Feedback
