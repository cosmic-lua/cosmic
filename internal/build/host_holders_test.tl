--- [`internal.build.host_holders`]: what this host's own processes hold, and what lsof(8) says they do.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local holders = require("internal.cosmic.holders")
local host_holders = require("internal.build.host_holders")

--- The program itself, for a process to find.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- What lsof(8) prints for a script to read, on macOS: a file's device and inode stand before its name, bytes it takes
--- for unprintable and a backslash are escaped, a control byte in a way that is also a plain name, and a socket's or a
--- pipe's name is no path. The own process's files count as seen and not as held; with no file named at all, nothing is
--- told.
local function test_what_lsof_prints_is_read_as_the_files_processes_hold()
  local text = table.concat({ "p7", "fcwd", "D0x1000004", "i12", "n/tmp/jos\\xc3\\xa9", "ftxt", "D0x1000004", "i13",
    "n/tmp/back\\\\slash x", "f3", "n->0xabc", "fpn", "n/tmp/tab\\there", "f4", "n/tmp/esc^[x", "p8", "fcwd", "i2", "n/", "" }, "\n")
  local seen: mut {string} = {}
  for _, one in ipairs(assert(host_holders.of_lsof(text, 8))) do
    seen[#seen + 1] = ("%d %s %s %s"):format(one.pid, tostring(one.dev), tostring(one.ino), one.path)
  end
  assert(table.concat(seen, "|") == "7 16777220 12 /tmp/josé|7 16777220 13 /tmp/back\\slash x|7 nil nil /tmp/tab\there" ..
      "|7 nil nil /tmp/esc^[x|7 nil nil /tmp/esc\x1bx",
    table.concat(seen, "|"))
  assert(host_holders.of_lsof("", 8) == nil and #assert(host_holders.of_lsof("p8\nfcwd\nn/\n", 8)) == 0)
end

--- This host's own processes are seen: a child is, by its working directory, and this one is not.
local function test_a_running_child_is_a_holder(tmp: string)
  assert(Fs.mkdirs(tmp .. "/held"))
  local started = Test.cosmic({ "-e", "local Fs = require('cosmic.fs') " ..
      "local _, _ = Fs.put(Fs.stdout, 'up\\n') assert(require('cosmic.clock').sleep(600000000000))" },
    { cwd = tmp .. "/held", stdout = "stream", timeout_ns = Child.FOREVER })
  local child = assert(Child.start(started.argv, started.options))
  assert(Test.line(Stream.lines(assert(child.stdout_stream))) == "up")
  local held = assert(host_holders.all())
  assert(holders.holder_of(tmp .. "/held", held) == child.pid)
  assert(child:stop(sys.SIGKILL))
  assert(child:wait())
  assert(holders.holder_of(tmp .. "/held", assert(host_holders.all())) == nil)
end
