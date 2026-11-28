local Json = require("cosmic.json")
local Clock = require("cosmic.clock")
local Sqlite = require("cosmic.sqlite")

local function records(): Json.Value
  local out: mut {Json.Value} = {}
  for i = 1, 1000 do
    out[i] = { id = i, name = "user" .. tostring(i), email = "u" .. tostring(i) .. "@example.com",
      active = i % 2 == 0, score = i / 7, tags = Json.array({ "a", "b", "c" }) }
  end
  return Json.array(out)
end

local text = assert(Json.encode(records()))

local function fib(n: integer): integer
  if n < 2 then return n end
  return fib(n - 1) + fib(n - 2)
end

local cases: {string: function(integer)} = {
  json_decode = function(n: integer) for _ = 1, n do local _ = Json.decode(text) end end,
  json_encode = function(n: integer) local v = records() for _ = 1, n do assert(Json.encode(v)) end end,
  sqlite_insert = function(n: integer)
    local db = assert(Sqlite.memory())
    assert(db:exec("create table w (id integer primary key, name text, score real)"))
    for i = 1, n * 1000 do
      assert(db:run("insert into w (id, name, score) values (?, ?, ?)", { i, "name", 1.5 }))
    end
  end,
  lua_fib = function(n: integer) for _ = 1, n do local _ = fib(24) end end,
  lua_tables = function(n: integer)
    for _ = 1, n do
      local out: mut {{id: integer, name: string, ok: boolean}} = {}
      for i = 1, 20000 do out[i] = { id = i, name = "x", ok = true } end
    end
  end,
  lua_strings = function(n: integer)
    for _ = 1, n do
      local parts: mut {string} = {}
      for i = 1, 20000 do parts[i] = ("%d:%s"):format(i, "abc") end
      local s = table.concat(parts, ",")
      local c = 0
      for _ in s:gmatch("%d+") do c = c + 1 end
    end
  end,
}
local reps = { json_decode = 30, json_encode = 30, sqlite_insert = 15, lua_fib = 6, lua_tables = 6, lua_strings = 4 }

local names: mut {string} = {}
for k in pairs(cases) do names[#names + 1] = k end
table.sort(names)
return function(argv: {string}): integer
  for _, name in ipairs(names) do
    local fn = cases[name]!
    local n = reps[name]!
    local best = math.huge
    for _ = 1, 7 do
      local t = Clock.monotonic_ns()
      fn(n)
      local d = (Clock.monotonic_ns() - t) / 1e9
      if d < best then best = d end
    end
    print(("%s %.6f"):format(name, best))
  end
  return 0
end
