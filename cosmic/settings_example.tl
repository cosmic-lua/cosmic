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

--- The later of two lines counts, so the narrow one stands below the wide one.
function Example.defaults()
  local text = "editor: wrap on\n*.md: wrap off\n"
  local notes, code = Settings.defaults(text, { "editor", "notes.md" }), Settings.defaults(text, { "editor", "main.tl" })
  local first, second = notes[1], code[1]
  assert(first ~= nil and first.name == "wrap" and first.value == "off")
  assert(second ~= nil and second.value == "on")
end

--- One line changes, and what a person wrote around it stays.
function Example.keep()
  local text = "# mine\nagent: model opus\n*.md: wrap off\n"
  assert(Settings.keep(text, "agent", "model", "haiku") == "# mine\nagent: model haiku\n*.md: wrap off\n")
  assert(Settings.keep(text, "agent", "model") == "# mine\n*.md: wrap off\n")
end

return Example
