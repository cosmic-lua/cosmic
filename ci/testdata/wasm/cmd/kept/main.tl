--- Run by core/wasm/page_check.mjs, which holds it to what it prints.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")

local function main(argv: {string}): integer
  if argv[1] == "child" then
    print("a child")
    return 0
  end
  local db = assert(Sqlite.open("kept.db", { writable = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS runs (at INTEGER)"))
  assert(db:exec("INSERT INTO runs VALUES (1)"))
  print("runs kept: " .. tostring(assert(db:one("SELECT count(*) FROM runs")):integer(1)))
  assert(db:close())
  assert(Clock.sleep(Clock.ms(5)))
  local again, env, fds, cwd = Proc.relaunch_command({ "child" })
  if again == nil then error(tostring(env)) end
  assert(Child.run(again, { timeout_ns = Clock.seconds(20), env = env, fds = fds, cwd = cwd }))
  local late = Fs.read("/late/word")
  if late ~= nil then print(late) end
  return 0
end

return main
