local Codec = require("cosmic.codec")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Secret = require("cosmic.web.secret")
local Session = require("cosmic.web.session")
local SessionCookie = require("cosmic.web.session.cookie")

local NEW <const> = "k3Jf9Lq0Zx7Rw2Ub8Tn5Vc1Hd6Ym4Ga0Pe7Sx2Wq9Ac"
local OLD <const> = "Qp8Ws2Ed5Rf7Tg1Yh3Uj6Ik9Ol0Pm4NbXz3Lk8Mv5Rs"

--- The data a store loads for `token`, nil where it names none; a store that failed raises.
local function loaded(store: Session.Store, token: string, now: integer, cookie: string): Session.Data?
  local data, why = store:load(token, now, cookie)
  if data == nil then error(tostring(why)) end
  if data == false then return nil end
  return data
end

local function data(values: mut {string: Json.Value}): Session.Data
  return { values = values, created = 1000, expires = 2000 }
end

local function unchanged(): Session.Changes
  return { set = {}, removed = {} }
end

local function sign(store: Session.Store, values: mut {string: Json.Value}): string
  return (assert(store:save("", data(values), unchanged(), 1500, "session")))
end

local function test_a_session_round_trips_with_its_dates()
  local store = SessionCookie.store{ keys = { NEW } }
  local token = sign(store, { user = "ada", n = 7, nested = { 1, 2 } })
  local got = assert(loaded(store, token, 1500, "session"))
  assert(got.values["user"] == "ada" and got.values["n"] == 7 and got.created == 1000 and got.expires == 2000)
  assert(got.stale ~= true and not store.revocable)
  local empty = assert(loaded(store, sign(store, {}), 1500, "session"))
  assert(next(empty.values) == nil)
end

--- A [`Json.null`] the session saved, in an array and in an object, nested too, loads back as [`Json.null`]: a session the
--- server wrote is never refused for what it holds.
local function test_a_null_inside_an_array_or_an_object_loads_back_as_null()
  local store = SessionCookie.store{ keys = { NEW } }
  local saved: mut {string: Json.Value} = { list = { 1, Json.null, 3 }, obj = { a = Json.null, b = 1 },
    nested = { { x = { Json.null } }, { 1, { 2 } } } }
  local got = assert(loaded(store, sign(store, saved), 1500, "session"))
  assert(assert(Json.encode(got.values)) == '{"list":[1,null,3],"nested":[{"x":[null]},[1,[2]]],"obj":{"a":null,"b":1}}')
  local a, _ = Json.get(got.values, { "obj", "a" })
  assert(got.values["obj"] ~= nil and a == Json.null)
end

local function test_flipping_any_character_of_a_token_makes_it_anonymous()
  local store = SessionCookie.store{ keys = { NEW } }
  local token = sign(store, { user = "ada" })
  for i = 1, #token do
    local c = token:sub(i, i)
    local flipped = token:sub(1, i - 1) .. (if c == "A" then "B" else "A" end) .. token:sub(i + 1)
    assert(loaded(store, flipped, 1500, "session") == nil, "character " .. tostring(i) .. " was not covered by the MAC")
  end
  assert(loaded(store, token .. "x", 1500, "session") == nil)
  assert(loaded(store, "", 1500, "session") == nil and loaded(store, ".", 1500, "session") == nil)
  assert(loaded(store, "a.b.c", 1500, "session") == nil)
end

local function test_an_expired_token_is_anonymous_at_the_instant_it_expires()
  local store = SessionCookie.store{ keys = { NEW } }
  local token = sign(store, { user = "ada" })
  assert(loaded(store, token, 1999, "session") ~= nil)
  assert(loaded(store, token, 2000, "session") == nil)
  assert(loaded(store, token, 9999, "session") == nil)
end

local function test_a_token_under_an_old_key_verifies_and_is_marked_stale()
  local old = SessionCookie.store{ keys = { OLD } }
  local rotated = SessionCookie.store{ keys = { NEW, OLD } }
  local token = sign(old, { user = "ada" })
  local got = assert(loaded(rotated, token, 1500, "session"))
  assert(got.stale == true and got.values["user"] == "ada")
  local fresh = sign(rotated, { user = "ada" })
  assert(assert(loaded(rotated, fresh, 1500, "session")).stale ~= true)
  assert(loaded(old, fresh, 1500, "session") == nil, "a retired key cannot sign what is read as new")
  local retired = SessionCookie.store{ keys = { NEW } }
  assert(loaded(retired, token, 1500, "session") == nil, "a key left out of the list is not accepted")
end

local function test_a_token_is_bound_to_its_cookie_name_and_context()
  local store = SessionCookie.store{ keys = { NEW } }
  local token = assert(store:save("", data({ user = "ada" }), unchanged(), 1500, "session"))
  assert(loaded(store, token, 1500, "remember") == nil)
  local other = SessionCookie.store{ keys = { NEW }, context = "another" }
  assert(loaded(other, token, 1500, "session") == nil)
end

local function test_a_saved_session_over_the_limit_is_refused_with_the_size()
  local store = SessionCookie.store{ keys = { NEW }, max_bytes = 300 }
  local token, why = store:save("", data({ blob = ("x"):rep(500) }), unchanged(), 1500, "session")
  assert(token == nil, "the cookie is over the limit")
  local words = tostring(why)
  assert(words:find("cookie would be %d+ bytes %(limit 300%)") ~= nil, words)
  assert(words:find("SQLite store", 1, true))
end

local function test_a_token_over_the_limit_is_anonymous_without_decoding_it()
  local big = SessionCookie.store{ keys = { NEW }, max_bytes = 4000 }
  local small = SessionCookie.store{ keys = { NEW }, max_bytes = 100 }
  local token = sign(big, { blob = ("x"):rep(300) })
  assert(loaded(big, token, 1500, "session") ~= nil)
  assert(loaded(small, token, 1500, "session") == nil)
end

--- A token for `body` signed as the store signs, for a payload the store
--- would never write.
local function forge(key: string, body: any, algorithm?: Hash.Algorithm): string
  local text = assert(Json.encode_any(body))
  local payload = Codec.base64url(text)
  local mac = Hash.hmac(algorithm or "sha512", key, "cosmic.web.session" .. "\0" .. "session" .. "\0" .. payload)
  return payload .. "." .. Codec.base64url(mac)
end

local function test_a_correctly_signed_payload_of_the_wrong_shape_is_anonymous()
  local store = SessionCookie.store{ keys = { NEW } }
  local good = { v = 1, c = 1000, e = 2000, d = { user = "ada" } }
  assert(loaded(store, forge(NEW, good), 1500, "session") ~= nil, "the forgery helper signs as the store does")
  -- The store signs with HMAC-SHA-512: a token signed with HMAC-SHA-256,
  -- as before, is anonymous once.
  assert(loaded(store, forge(NEW, good, "sha256"), 1500, "session") == nil)
  assert(loaded(store, forge(NEW, { v = 2, c = 1000, e = 2000, d = {} }), 1500, "session") == nil) -- checked: literal_needs_type
  assert(loaded(store, forge(NEW, { v = 1, c = "x", e = 2000, d = {} }), 1500, "session") == nil) -- checked: literal_needs_type
  assert(loaded(store, forge(NEW, { v = 1, c = 1000, e = 2000.5, d = {} }), 1500, "session") == nil) -- checked: literal_needs_type
  assert(loaded(store, forge(NEW, { v = 1, c = 1000, e = 2000, d = "text" }), 1500, "session") == nil)
  assert(loaded(store, forge(NEW, { 1, 2, 3 }), 1500, "session") == nil)
end

local function test_a_weak_or_missing_key_is_refused_when_the_store_is_made()
  local ok, why = pcall(SessionCookie.store, { keys = { "short" } })
  assert(not ok and tostring(why):find("key 1", 1, true) ~= nil and tostring(why):find("short,", 1, true) == nil)
  ok, why = pcall(SessionCookie.store, { keys = {} })
  assert(not ok and tostring(why):find("one to five keys", 1, true) ~= nil)
  local six: mut {string} = {}
  for i = 1, 6 do
    six[i] = Secret.generate()
  end
  ok = pcall(SessionCookie.store, { keys = six }) -- checked: alternatives_as_value
  assert(not ok)
end

local function test_destroy_does_nothing_because_a_cookie_cannot_be_revoked()
  local store = SessionCookie.store{ keys = { NEW } }
  local token = sign(store, { user = "ada" })
  assert(store:destroy(token))
  assert(loaded(store, token, 1500, "session") ~= nil, "the copy of the cookie is still good")
end

local function nest(levels: integer): Json.Value
  local value: Json.Value = 1
  for _ = 1, levels do
    value = { value }
  end
  return value
end

local function test_save_refuses_what_load_cannot_read()
  local store = SessionCookie.store{ keys = { NEW } }
  local at = sign(store, { deep = nest(Session.MAX_DEPTH - 1) })
  assert(loaded(store, at, 1500, "session") ~= nil, "a value at the limit loads back")
  local token, why = store:save("", data({ deep = nest(Session.MAX_DEPTH) }), unchanged(), 1500, "session")
  assert(token == nil and tostring(why):find("cannot encode", 1, true) ~= nil, tostring(why))
end

local function test_the_keys_are_copied_when_the_store_is_made()
  local keys = { NEW }
  local store = SessionCookie.store{ keys = keys }
  local token = sign(store, { user = "ada" })
  keys[1] = OLD
  assert(loaded(store, token, 1500, "session") ~= nil, "changing the list afterwards changes no key")
  assert(sign(store, { user = "ada" }) == token)
end
