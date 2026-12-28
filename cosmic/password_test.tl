--- The hashes against RFC 7914's vectors and OpenSSL's, what a kept text may say, and that the other tasks run while
--- one is made.

local Clock = require("cosmic.clock")
local Password = require("cosmic.password")
local Poll = require("cosmic.poll")

local record Known
  password: string
  kept: string
end

--- The first two are RFC 7914's, section 12, the rest made with Python's hashlib (OpenSSL's scrypt).
local known: {Known} = {
  { password = "password", kept = "$scrypt$ln=10,r=8,p=16$TmFDbA$/bq+HJ00cgB4VucZDQHp/nxq18vII3gw53N2Y0s3MWI" },
  { password = "pleaseletmein", kept = "$scrypt$ln=14,r=8,p=1$U29kaXVtQ2hsb3JpZGU$cCO9yzr9c0hGHAbNgf046/2o+7qQT44+qbVD9lRdofI" },
  { password = "a\0b", kept = "$scrypt$ln=15,r=8,p=3$MDEyMzQ1Njc4OWFiY2RlZg$uuJ19Y6WTYNP1TzC2lbkF5+7eIFevOz+K29vY0wM6CE" },
  { password = "", kept = "$scrypt$ln=1,r=1,p=1$cw$IGNYDd2OSIkcptLMLmaYepbRHocCZMtfEtYxVJFn4TA" },
  { password = ("x"):rep(200), kept = "$scrypt$ln=6,r=3,p=5$////////////////////////////////////////////$5baJ1WAwOKN0DuZApOZkQGD2oDcaGMNm1wDAht0ZO90" },
  { password = "one", kept = "$scrypt$ln=4,r=32,p=2$c2FsdA$9fKzyX+XUUCFhX866mrSXsJQNmLgWZuM/b+UmQmMLts" },
}

--- Whether `password` is the one `kept` was made from, where the text is a hash.
local function right(password: string, kept?: string): boolean
  local ok, why = Password.verify(password, kept)
  if ok == nil then assert(why.kind == "mismatch", tostring(why)) end
  return ok == true
end

local function test_known_hashes()
  for _, each in ipairs(known) do
    assert(right(each.password, each.kept), each.kept)
    assert(not right(each.password .. " ", each.kept), each.kept)
  end
end

local function test_a_new_hash_verifies_and_never_repeats()
  local first, second = assert(Password.hash("correct horse")), assert(Password.hash("correct horse"))
  assert(first ~= second, first)
  assert(first:find("^%$scrypt%$ln=15,r=8,p=3%$[%w+/]+%$[%w+/]+$") == 1 and #first == 22 + 22 + 1 + 43, first)
  assert(right("correct horse", first))
  assert(not right("correct horsf", first))
end

--- No account is a mismatch, after as much work as a wrong password takes.
local function test_no_kept_text_takes_as_long_as_one()
  local kept = assert(Password.hash("a"))
  local function cost(text: string?): integer
    local since = Clock.cpu_ns()
    assert(not right("b", text))
    return Clock.cpu_ns() - since
  end
  local known_name, unknown_name = cost(kept), cost(nil)
  assert(unknown_name * 2 > known_name and known_name * 2 > unknown_name, ("%d and %d ns"):format(known_name, unknown_name))
end

--- A text that is no hash, or asks for more than a server should give, fails before any work, and its Failure does not
--- show it.
local function test_other_texts_are_refused()
  local salt, hash = "TmFDbA", "/bq+HJ00cgB4VucZDQHp/nxq18vII3gw53N2Y0s3MWI"
  local texts: {string} = {
    "", "correct horse", "$2b$12$abcdefghijklmnopqrstuv", "$argon2id$v=19$m=19456,t=2,p=1$" .. salt .. "$" .. hash,
    "$scrypt$ln=0,r=8,p=1$" .. salt .. "$" .. hash,
    "$scrypt$ln=18,r=8,p=1$" .. salt .. "$" .. hash,
    "$scrypt$ln=17,r=8,p=5$" .. salt .. "$" .. hash,
    "$scrypt$ln=16,r=1,p=1$" .. salt .. "$" .. hash,
    "$scrypt$ln=99,r=8,p=1$" .. salt .. "$" .. hash,
    "$scrypt$ln=10,r=0,p=1$" .. salt .. "$" .. hash,
    "$scrypt$ln=10,r=33,p=1$" .. salt .. "$" .. hash,
    "$scrypt$ln=10,r=8,p=0$" .. salt .. "$" .. hash,
    "$scrypt$ln=10,r=8,p=17$" .. salt .. "$" .. hash,
    "$scrypt$ln=10,r=8,p=16$" .. salt .. "$" .. hash:sub(1, 22),
    "$scrypt$ln=10,r=8,p=16$" .. salt .. "$" .. hash .. "\n",
    "$scrypt$ln=10,r=8,p=16$" .. salt .. "=$" .. hash,
    "$scrypt$ln=10,r=8,p=16$$" .. hash,
  }
  for _, text in ipairs(texts) do
    local answer, why = Password.verify("password", text)
    assert(answer == nil and why.kind == "other" and tostring(why):find("not a supported scrypt hash", 1, true) ~= nil, text)
    assert(text == "" or tostring(why):find(text, 1, true) == nil, text)
  end
end

--- Another task runs many times while two hashes are made, and the hashes take turns in the order they were asked for.
local function test_other_tasks_run_meanwhile()
  local order: mut {integer} = {}
  local turns, left = 0, 2
  Poll.run(function()
    for i = 1, 2 do
      Poll.spawn(function()
        assert(Password.hash("p"))
        order[#order + 1] = i
        left = left - 1
      end)
    end
    while left > 0 do
      assert(Clock.sleep(0))
      turns = turns + 1
    end
  end)
  assert(order[1] == 1 and order[2] == 2)
  -- 2 hashes of 192 MiB mixed, 1 MiB a step.
  assert(turns > 300, tostring(turns))
end

--- Past 32 that wait, a hash fails at once; one made where a task cannot yield does not wait.
local function test_a_crowd_is_bounded()
  local failed, first = 0, ""
  Poll.run(function()
    local tasks: mut {Poll.Task} = {}
    for i = 1, 35 do
      tasks[i] = Poll.spawn(function()
        local text, why = Password.hash("p")
        if text == nil and why.kind == "timeout" then
          failed = failed + 1
          first = tostring(why)
        end
      end)
    end
    assert(Clock.sleep(0))
    assert(failed == 2, tostring(failed))
    local names = { "b", "a" }
    table.sort(names, function(a: string, b: string): boolean
      assert(right("password", known[1]!.kept))
      return a < b
    end)
    for _, task in ipairs(tasks) do
      task:cancel()
    end
  end)
  assert(first:find("32 hashes are already waiting", 1, true) ~= nil, first)
  Poll.run(function() assert(right("password", known[1]!.kept)) end)
end

--- A cancelled hash fails as cancelled, a killed one is gone, and either gives its turn to the next.
local function test_a_stopped_hash_gives_its_turn_on()
  local kind = ""
  Poll.run(function()
    local first = Poll.spawn(function()
      local text, why = Password.hash("p")
      assert(text == nil)
      kind = why.kind
    end)
    local second = Poll.spawn(function() local _, _ = Password.hash("p") end)
    assert(Clock.sleep(0))
    first:cancel()
    assert(first:join())
    assert(Clock.sleep(0))
    second:cancel()
    assert(Password.verify("password", known[1]!.kept))
  end)
  assert(kind == "cancelled", kind)
  -- A run that ends with a hash under way leaves none waiting in the next.
  Poll.run(function()
    local task = Poll.spawn(function() local _, _ = Password.hash("p") end)
    assert(Clock.sleep(0))
    task:kill()
  end)
  Poll.run(function() assert(Password.verify("password", known[1]!.kept)) end)
end
