--- Reads in copies of the process ([`internal.build.fix.read_fan`]) keep what the run's own read of each file would make,
--- under the key it is looked up by, and leave a file that does not parse to the run.
local FixRead = require("internal.build.fix.read")
local Proc = require("cosmic.proc")
local ReadFan = require("internal.build.fix.read_fan")
local ReadMemo = require("internal.build.fix.read_memo")
local Sqlite = require("cosmic.sqlite")
local SyntaxNode = require("internal.build.syntax_node")
local Test = require("cosmic.test")
local check_memo = require("internal.build.check_memo")
local fanout = require("internal.build.compile_fanout")

Test.policy{}

local function test_a_fan_keeps_what_the_run_would_read_of_each_file_and_leaves_a_refused_one()
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  local least, meminfo = fanout.least, fanout.meminfo
  fanout.least = 2
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  local db = assert(Sqlite.memory())
  assert(check_memo.prepare(db, "read", true))
  local due: mut {{string}} = {}
  for index = 1, 8 do
    local name = "a" .. tostring(index) .. ".tl"
    -- A key holds bytes of any kind, the framing's own among them.
    due[#due + 1] = { name, "--- One.\nlocal function f" .. tostring(index) .. "(): integer\n  return 1\nend\n" ..
        "return { f = f" .. tostring(index) .. " }\n", "key:" .. tostring(index) .. "\n9:" }
  end
  -- A test file that requires a module and returns early: what the tree checks keep of it is read too.
  due[#due + 1] = { "b_test.tl", "local Fs = require(\"cosmic.fs\")\nif Fs == nil then\n  return\nend\n" ..
      "local function test_x()\n  assert(Fs.read ~= nil)\nend\n", "test-key" }
  due[#due + 1] = { "refused.tl", "local = \n", "refused" }
  local kept = ReadFan.fan(db, "read", due)
  fanout.least, fanout.meminfo = least, meminfo
  assert(kept == 9, "the copies kept " .. tostring(kept))
  for index = 1, 9 do
    local one = assert(due[index])
    local file, source, key = assert(one[1]), assert(one[2]), assert(one[3])
    local chunk = assert(SyntaxNode.parse(source, file))
    local own = ReadMemo.encode(FixRead.off(file, chunk, source, {}, {}, true))
    assert(check_memo.get(db, "read", key) == own, file .. ": the copy's read is not the run's")
  end
  assert(check_memo.get(db, "read", "refused") == nil, "a file that does not parse was kept")
end
