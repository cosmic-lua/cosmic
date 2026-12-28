--- Worked examples for [`cosmic.settings`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other test.

local Settings = require("cosmic.settings")

local record Example
end

--- Each setting gets one line, with its allowed values in a trailing comment.
function Example.text()
  local text = Settings.text({
    { name = "wrap", value = "on", choices = { "on", "off" } },
    { name = "size", value = "14", least = 10, most = 30 },
    { name = "city", value = "New York" },
  })
  assert(text == "wrap on        # on, off\nsize 14        # 10 to 30\ncity New York\n")
end

--- Each line sets one setting. An invalid value is refused with the allowed values.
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

--- When two matching lines set the same setting, the later line wins, so narrower patterns go below wider ones.
function Example.defaults()
  local text = "editor: wrap on\n*.md: wrap off\n"
  local notes, code = Settings.defaults(text, { "editor", "notes.md" }), Settings.defaults(text, { "editor", "main.tl" })
  local first, second = notes[1], code[1]
  assert(first ~= nil and first.name == "wrap" and first.value == "off")
  assert(second ~= nil and second.value == "on")
end

--- Updating or removing one line leaves the surrounding lines and comments unchanged.
function Example.keep()
  local text = "# mine\nagent: model opus\n*.md: wrap off\n"
  assert(Settings.keep(text, "agent", "model", "haiku") == "# mine\nagent: model haiku\n*.md: wrap off\n")
  assert(Settings.keep(text, "agent", "model") == "# mine\n*.md: wrap off\n")
end

return Example
