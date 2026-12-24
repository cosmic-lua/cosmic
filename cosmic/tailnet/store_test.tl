--- [`cosmic.tailnet.store`]: a directory store keeps names across
--- stores of the same directory, in a file its owner alone reads.
local Fs = require("cosmic.fs")
local Store = require("cosmic.tailnet.store")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_directory_store_keeps_names_for_the_next(tmp: string)
  local dir = tmp .. "/deep/state"
  local store = Store.dir(dir)
  assert(store:read("machine") == false)
  assert(Fs.stat(dir) == nil, "nothing is made before a write")
  assert(store:write("machine", "privkey:one"))
  assert(store:write("node", "privkey:two"))
  assert(store:write("machine", "privkey:three"))
  local again = Store.dir(dir)
  assert(again:read("machine") == "privkey:three")
  assert(again:read("node") == "privkey:two")
  assert(again:read("other") == false)
  assert((assert(Fs.stat(dir .. "/tailnet.state")).mode & 0x1ff) == 0x180)
  assert((assert(Fs.stat(dir)).mode & 0x1ff) == 0x1c0)
end

local function test_a_store_that_does_not_read_says_why(tmp: string)
  assert(Fs.write(tmp .. "/tailnet.state", "not json", 0x180))
  local value, why = Store.dir(tmp):read("machine")
  assert(value == nil and why.message:find("tailnet: the state", 1, true) ~= nil, tostring(why))
end

--- Keys another user could have written, or could read, are refused:
--- a directory others may write, or a state file others may read.
local function test_a_store_open_to_others_is_refused(tmp: string)
  local open_dir = tmp .. "/open"
  assert(Fs.mkdirs(open_dir))
  assert(Fs.chmod(open_dir, 0x1ff))
  assert(Fs.write(open_dir .. "/tailnet.state", '{"machine": "privkey:planted"}', 0x180))
  local value, why = Store.dir(open_dir):read("machine")
  assert(value == nil and why.message:find("writable by its group or others", 1, true) ~= nil, tostring(why))
  local wrote, why2 = Store.dir(open_dir):write("machine", "privkey:mine")
  assert(wrote == nil and why2.message:find("writable by its group or others", 1, true) ~= nil, tostring(why2))

  local readable = tmp .. "/readable"
  assert(Fs.mkdirs(readable, 0x1c0))
  assert(Fs.chmod(readable, 0x1c0))
  assert(Fs.write(readable .. "/tailnet.state", '{"machine": "privkey:seen"}', 0x1a4))
  assert(Fs.chmod(readable .. "/tailnet.state", 0x1a4))
  local value2, why3 = Store.dir(readable):read("machine")
  assert(value2 == nil and why3.message:find("chmod 600", 1, true) ~= nil, tostring(why3))
end

local function test_a_memory_store()
  local store = Store.memory()
  assert(store:read("a") == false)
  assert(store:write("a", "b"))
  assert(store:read("a") == "b")
end
