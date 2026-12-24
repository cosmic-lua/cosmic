--- Worked examples for [`cosmic.password`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test.

local Attempts = require("cosmic.web.attempts")
local Clock = require("cosmic.clock")
local Password = require("cosmic.password")
local Url = require("cosmic.url")
local Web = require("cosmic.web")

local record Example end

--- What a sign-up keeps: a text of its own for each account, though two
--- people choose one password.
function Example.hash()
  local kept = assert(Password.hash("correct horse"))
  print(kept:sub(1, 22)) -- $scrypt$ln=15,r=8,p=3$
  assert(kept:sub(1, 22) == "$scrypt$ln=15,r=8,p=3$")
  assert(kept ~= assert(Password.hash("correct horse")))
end

--- A login. A name no account has costs the time of one that has, and a
--- wrong guess is counted before the hash is made, so that guesses sent
--- at once do not all see the count from before.
function Example.verify()
  local accounts: {string: string} = { ada = assert(Password.hash("correct horse")) }
  local guesses = Attempts.limiter{ limit = 2, window_ns = Clock.minutes(1) }
  local app = Web.app{ routes = { Web.post("/login", function(req: Web.Request): Web.Response
    local query = assert(req:query())
    local password = assert(req:text())
    local key = Attempts.client_key(req)
    local wait_ns = guesses:wait_ns(key)
    if wait_ns > 0 then return Attempts.too_many(wait_ns) end
    guesses:failed(key)
    local kept = accounts[Url.query_last(query, "name") or ""]
    local ok, why = Password.verify(password, kept)
    if ok == nil then
      if why.kind ~= "mismatch" then error(tostring(why)) end
      return Web.text("wrong name or password", { status = 401 })
    end
    guesses:reset(key)
    return Web.text("welcome")
  end) } }
  local client = Web.test_client(app)
  print(client:post("/login?name=ada", { body = "correct horse" }).body)
  assert(client:post("/login?name=ada", { body = "correct horse" }).status == 200)
  assert(client:post("/login?name=ada", { body = "guess" }).status == 401)
  assert(client:post("/login?name=nobody", { body = "guess" }).status == 401)
  assert(client:post("/login?name=ada", { body = "correct horse" }).status == 429)
end

return Example
