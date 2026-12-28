--- Worked examples for [`cosmic.watch`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local Watch = require("cosmic.watch")

-- A worker's filter refuses to watch files unless it can hold a root of its own.
Test.policy{ grants = { { calls = "nest" } }, requires = { "nest" } }

local record Example
end

--- A task that reads a file again each time it changes, whoever writes it.
function Example.open()
  local dir = assert(Fs.mkdtemp("watch-"))
  assert(Fs.write(dir .. "/style.css", "red"))
  Poll.run(function()
    local seen = ""
    local watch <close> = assert(Watch.open({ dir .. "/style.css" }))
    local following = Poll.spawn(function()
      repeat
        seen = Fs.read(dir .. "/style.css") or ""
      until seen == "blue" or watch:wait() == nil
    end)
    assert(Fs.write(dir .. "/style.css", "blue"))
    assert(following:join())
    assert(seen == "blue")
  end)
  assert(Fs.remove_tree(dir))
end

return Example
