--- Worked examples for [`cosmic.defer`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")

local record Example
end

--- A file made under another name, then renamed into place: the draft is
--- removed however the function ends, a raise included.
function Example.new()
  local tmp = assert(Fs.mkdtemp("cosmic-defer-example-"))
  local function save(text: string)
    local draft = tmp .. "/note.draft"
    local _ <close> = Defer.new(function() local _, _ = Fs.remove(draft) end)
    assert(Fs.write(draft, text))
    if text == "" then error("a note has text") end
    assert(Fs.rename(draft, tmp .. "/note"))
  end
  save("buy milk")
  assert(Fs.read(tmp .. "/note") == "buy milk")
  local ran, why = pcall(save, "")
  print(ran, why) -- false, and "a note has text" after the place it was raised
  assert(not ran and tostring(why):find("a note has text", 1, true) ~= nil)
  assert(Fs.stat(tmp .. "/note.draft") == nil)
  assert(Fs.read(tmp .. "/note") == "buy milk")
  assert(Fs.remove_tree(tmp))
end

return Example
