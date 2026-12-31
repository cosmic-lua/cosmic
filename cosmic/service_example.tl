--- Worked examples for [`cosmic.service`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test -- see doc/design.md's `examples` table.

local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- A counter: `echo add 2 > ctl` adds to it, `log` has each value that it had, and `event` waits for the next one.
function Example.folder()
  local dir = assert(Fs.mkdtemp("service-"))
  Poll.run(function()
    local count = 0
    local log = Service.log()
    local files <close> = assert(Directory.serve(dir .. "/counter", Service.folder({
      ctl = Service.control(function(): string return ("count %d\n"):format(count) end,
        function(name: string, value: string): (true) | (nil, Failure)
          local more = math.tointeger(tonumber(value))
          if name ~= "add" or more == nil then return nil, Failure.new("use: add NUMBER") end
          count = count + more
          log:append(("%d\n"):format(count))
          return true
        end),
      log = Service.file(log:file()),
      event = Service.file(log:event("log")),
    })))
    -- Who waits opens `event` before it reads `log`.
    local event <close> = assert(Fs.open_read(dir .. "/counter/event"))
    assert(Fs.append(dir .. "/counter/ctl", "add 2\nadd 3\n"))
    assert(event:read(100) == '{"file":"log","size":4}\n')
    assert(Fs.read(dir .. "/counter/ctl") == "count 5\n")
    assert(Fs.read(dir .. "/counter/log") == "2\n5\n")
    log:finish()
    assert(event:read(100) == false, "it ends with the log")
    files:close()
  end)
  assert(Fs.remove_tree(dir))
end

return Example
