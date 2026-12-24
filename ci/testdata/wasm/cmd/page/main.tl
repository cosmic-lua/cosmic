--- Run by core/wasm/host_check.mjs, which holds it to what it prints.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

local function main(): integer
  -- More turns than the interpreter's loop takes before it renews itself on wasm.
  local turns = 0
  for i = 1, 3000000 do
    turns = turns + (if i % 3 == 0 then 1 else 0 end)
  end
  print("turns " .. tostring(turns))
  Poll.run(function()
    for i = 1, 2 do
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(60 - 25 * i)))
        print("task " .. tostring(i))
      end)
    end
  end)
  local stream = assert(sys.open("/dev/url/echo:", sys.O_RDWR | sys.O_NONBLOCK, 0))
  assert(sys.write(stream, "hello"))
  assert(Poll.readable(stream, Clock.seconds(5)))
  print("echo " .. assert(sys.read(stream, 100)))
  local db <close> = assert(Sqlite.open("/data/visits.db", { writable = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS visits (id INTEGER PRIMARY KEY); INSERT INTO visits DEFAULT VALUES"))
  print("visits " .. tostring(assert(db:one("SELECT count(*) FROM visits")):as_text(1)))
  return 7
end

return main
