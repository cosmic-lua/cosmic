--- Worked examples for [`cosmic.edit`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See the `examples` table in doc/design.md.

local Edit = require("cosmic.edit")
local Fs = require("cosmic.fs")

local record Example
end

--- Two replacements in a file, in one write. An old text that the file does
--- not hold once is refused, by its index in the list, and the file stays
--- as it was.
function Example.file()
  local dir = assert(Fs.mkdtemp("cosmic-edit-example-"))
  local path = dir .. "/notes.md"
  assert(Fs.write(path, "# Notes\n\nFix teh parser.\nstatus: open\n"))
  local made = assert(Edit.file(path, {
    { old = "teh", new = "the" },
    { old = "status: open", new = "status: done" },
  }))
  print(made, Fs.read(path))
  assert(made == 2 and Fs.read(path) == "# Notes\n\nFix the parser.\nstatus: done\n")
  local again, why = Edit.file(path, { { old = "teh", new = "the" } })
  print(why) -- Could not find edits[1] in ...
  assert(again == nil and why.message:find("edits[1]", 1, true) ~= nil and Fs.read(path) == "# Notes\n\nFix the parser.\nstatus: done\n")
  assert(Fs.remove_tree(dir))
end

--- The same replacements on text a program already holds. The third argument is the name a failure gives the text,
--- and the fourth is what it calls the old text. Text found twice fails. Include more surrounding text to tell the
--- two apart.
function Example.apply()
  local config = "[dev]\nport = 80\n[prod]\nport = 80\n"
  local vague, why = Edit.apply(config, { { old = "port = 80", new = "port = 443" } }, "app.toml", "old")
  print(why) -- Found more than one occurrence of edits[0] in app.toml. ...
  assert(vague == nil and tostring(why):find("more than one occurrence of edits[0] in app.toml", 1, true) ~= nil)
  local edited = assert(Edit.apply(config, { { old = "[prod]\nport = 80", new = "[prod]\nport = 443" } }, "app.toml", "old"))
  print(edited)
  assert(edited == "[dev]\nport = 80\n[prod]\nport = 443\n")
end

return Example
