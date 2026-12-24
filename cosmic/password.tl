--- Hashes of passwords, to keep in a database in place of the passwords:
--- slow and large in memory on purpose, so that whoever steals the
--- database can try few guesses.
---
---     local kept = assert(Password.hash("correct horse"))
---     assert(Password.verify("correct horse", kept))
---     local ok, why = Password.verify("battery staple", kept)
---     assert(ok == nil and why.kind == "mismatch")
---
--- The hash is scrypt (RFC 7914) with N = 2^15, r = 8 and p = 3: 32 MiB of
--- memory and some tenths of a second of one CPU. In a task of
--- [`Poll.run`], as every handler of [`cosmic.web`] is, it works a
--- millisecond at a time and the other tasks run between, so a login holds
--- no other visitor up. Hashes of one process then take turns, first come
--- first served, and take the memory of one. At most 32 wait for a turn,
--- some seconds in all: one more fails at once, with kind "timeout", as it
--- would wait too long, so a login page can send a 503.
---
--- So these calls wait, as a network call does. A login that limits wrong
--- guesses with [`cosmic.web.attempts`] records the failure before it
--- calls [`Password.verify`], and resets it after the right password, as
--- the web security guide shows.
---
--- For random keys and tokens, which no one can guess, [`Hash.sha256`] is
--- enough. To sign in to a service that speaks SRP, see [`cosmic.srp`].
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Scrypt = require("internal.cosmic.scrypt")

local record Password
end

--- What a kept text says: scrypt's costs, the salt and the hash.
local record Kept
  log2_n: integer
  r: integer
  p: integer
  salt: string
  hash: string
end

--- The costs of a new hash. OWASP's Password Storage Cheat Sheet holds
--- them equal to N = 2^17 with p = 1, which takes four times the memory.
local LOG2_N <const>, R <const>, P <const> = 15, 8, 3

local SALT_BYTES <const> = 16
local HASH_BYTES <const> = 32

--- The most a kept text may ask for: the memory of N = 2^17 and r = 8,
--- and 4 times the mixing of that with p = 1, some 5 times a new hash's.
local MOST_BYTES <const> = 128 * 1024 * 1024
local MOST_MIXED <const> = 4 * MOST_BYTES
local MOST_P <const> = 16
local MOST_R <const> = 32

--- The most hashes that wait for a turn.
local MOST_WAITING <const> = 32

local WRONG <const> = "password: the password is wrong"

--- Whose hash is being made. Only one is at a time: they share one
--- thread, so two at once would end no sooner and hold twice the memory.
local turns = Poll.lock("password: another hash is being made")

--- How many hashes hold the turn or wait for it.
local asked = 0

--- scrypt's key for `password`: a step at a time in a task, at one go
--- elsewhere, and where the task cannot yield (within a comparison of
--- `table.sort`).
local function derived(password: string, salt: string, log2_n: integer, r: integer, p: integer): (string) | (nil, Failure)
  local shared = Poll.in_task() and coroutine.isyieldable()
  local held = false
  if shared then
    if asked > MOST_WAITING then
      return nil, Failure.timeout("password: " .. tostring(MOST_WAITING) .. " hashes wait for their turn already")
    end
    asked = asked + 1
  end
  local _ <close> = Defer.new(function()
    if held then turns:release() end
    if shared then asked = asked - 1 end
  end)
  if shared then
    local ok, why = turns:acquire()
    if ok == nil then return nil, why end
    held = true
  end
  local run_opened, refused = Scrypt.start(password, salt, log2_n, r, p)
  if run_opened == nil then return nil, refused end
  local run <close> = run_opened
  while true do
    local key = run:step()
    if key ~= nil then return key end
    if shared then
      local ok, why = Clock.sleep(0)
      if ok == nil then return nil, why end
    end
  end
end

--- The bytes of base64 written without its `=`.
local function unpadded(text: string): string?
  local bytes, _ = Codec.unbase64(text .. ("="):rep(-#text % 4))
  return bytes
end

--- What `text` says, or nil where it is no scrypt hash this module takes.
local function read(text: string): Kept?
  local ln, r_text, p_text, salt_text, hash_text = text:match(
    "^%$scrypt%$ln=(%d%d?),r=(%d%d?),p=(%d%d?)%$([%w+/]+)%$([%w+/]+)$")
  if ln == nil or salt_text == nil or hash_text == nil then return nil end
  local log2_n, r, p = math.tointeger(ln), math.tointeger(r_text), math.tointeger(p_text)
  local salt, hash = unpadded(salt_text), unpadded(hash_text)
  if log2_n == nil or r == nil or p == nil or salt == nil or hash == nil then return nil end
  if r < 1 or r > MOST_R or p < 1 or p > MOST_P or #hash ~= HASH_BYTES then return nil end
  if log2_n < 1 or log2_n >= 16 * r or log2_n > 24 then return nil end
  local bytes = (128 * r) << log2_n
  if bytes > MOST_BYTES or bytes * p > MOST_MIXED then return nil end
  return { log2_n = log2_n, r = r, p = p, salt = salt, hash = hash }
end

--- The text to keep for `password`, with a new random salt:
--- `$scrypt$ln=15,r=8,p=3$SALT$HASH`, the form passlib and others read.
--- Nil and a Failure where the system refuses the memory, or, of kind
--- "cancelled", where the task was cancelled meanwhile, or, of kind
--- "timeout", where too many wait.
function Password.hash(password: string): (string) | (nil, Failure)
  local salt, no_salt = Rand.entropy(SALT_BYTES)
  if salt == nil then return nil, no_salt end
  local hash, why = derived(password, salt, LOG2_N, R, P)
  if hash == nil then return nil, why end
  return ("$scrypt$ln=%d,r=%d,p=%d$%s$%s"):format(LOG2_N, R, P, (Codec.base64(salt):gsub("=", "")),
    (Codec.base64(hash):gsub("=", "")))
end

--- True where `password` is the one `kept` was made from; for another,
--- nil and a Failure of kind "mismatch". Pass nil as `kept` where there
--- is no such account: that is a mismatch too, after the work of one
--- that [`Password.hash`] made, so its time does not tell which names
--- exist.
---
--- `kept` is what [`Password.hash`] returned, or a scrypt hash another
--- program wrote in that form, of 32 bytes, with at most 128 MiB of
--- memory, mixed 4 times at most (N * r * p of 2^22), and p = 16. A hash
--- of other costs takes another time, which does tell that its name
--- exists: replace it with a new one at the next right password. Another
--- text, and what fails [`Password.hash`], give a Failure of another
--- kind.
function Password.verify(password: string, kept: string?): (true) | (nil, Failure)
  if kept == nil then
    local done, why = derived(password, ("\0"):rep(SALT_BYTES), LOG2_N, R, P)
    if done == nil then return nil, why end
    return nil, Failure.mismatch(WRONG)
  end
  local said = read(kept)
  if said == nil then
    return nil, Failure.new("password: the kept text is no scrypt hash this module takes " ..
        "($scrypt$ln=15,r=8,p=3$SALT$HASH, as Password.hash makes)")
  end
  local hash, why = derived(password, said.salt, said.log2_n, said.r, said.p)
  if hash == nil then return nil, why end
  if not Hash.equal(hash, said.hash) then return nil, Failure.mismatch(WRONG) end
  return true
end

return Password
