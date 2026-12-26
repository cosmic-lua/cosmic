--- Worked examples for [`cosmic.settings`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other test.

local Settings = require("cosmic.settings")

local record Example
end

--- Each setting has a line, with what it may be behind it.
function Example.text()
  local text = Settings.text({
    { name = "wrap", value = "on", choices = { "on", "off" } },
    { name = "size", value = "14", least = 10, most = 30 },
    { name = "city", value = "New York" },
  })
  assert(text == "wrap on        # on, off\nsize 14        # 10 to 30\ncity New York\n")
end

--- One line sets one setting, and a value that it cannot have is refused with those that it can.
function Example.changes()
  local list: {Settings.Setting} = {
    { name = "wrap", value = "on", choices = { "on", "off" } },
    { name = "size", value = "14", least = 10, most = 30 },
  }
  local changes = Settings.changes(list, "size 16  # 10 to 30\n")!
  local first = changes[1]
  assert(#changes == 1 and first ~= nil and first.name == "size" and first.value == "16")
  local _, why = Settings.changes(list, "wrap maybe")
  assert(tostring(why) == "wrap is one of on, off at line 1")
end

return Example
