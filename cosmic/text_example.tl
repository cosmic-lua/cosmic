--- Worked examples for [`cosmic.text`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Edit = require("cosmic.edit")
local Json = require("cosmic.json")
local Text = require("cosmic.text")

local record Example
end

--- A person types while an agent edits the same text, each with an undo of their own. The editor of the person gives its whole
--- text back, and names the version that it showed, so what the agent did since stays.
function Example.new()
  local text = Text.new("# Plan\n\nFix teh parser.\n")
  local shown, seen = text:body(), text:version()
  local edited = Edit.apply(text:body(), { { old = "teh", new = "the" } }, "plan.md", "old")!
  text:set(edited, { by = "agent" })!
  text:set(shown .. "Then test it.\n", { by = "will", version = seen, typed = true })!
  print(text:body())
  assert(text:body() == "# Plan\n\nFix the parser.\nThen test it.\n")
  text:undo("agent")
  assert(text:body() == "# Plan\n\nFix teh parser.\nThen test it.\n")
  text:undo("will")
  assert(text:body() == shown)
end

--- A mark stays on its words, whatever changes around them, and covers what takes their place.
function Example.mark()
  local text = Text.new("one two three")
  local mark = text:mark(5, 7)
  text:replace(1, 0, "zero ")!
  assert(text:body():sub(mark.start, mark.stop) == "two")
  text:replace(mark.start, mark.stop, "2 and a half")!
  assert(text:body():sub(mark.start, mark.stop) == "2 and a half")
  assert(text:body() == "zero one 2 and a half three")
end

--- The places of a browser are UTF-16 units from 0, where a letter outside of the first 65,536 is two of them.
function Example.utf16()
  local text = Text.new("né 😀 x\n")
  local at = assert(text:body():find("x", 1, true))
  assert(text:utf16_of(at) == 6)
  assert(text:utf16_start(6) == at)
  assert(text:line_of(at) == 1)
end

--- JSON holds a text with its undo while no program runs.
function Example.restore()
  local text = Text.new("one")
  text:replace(4, 3, " two", { by = "will" })!
  local kept = Json.encode_any(text:save())!
  local again = Text.restore(Json.decode(kept)!)!
  assert(again:body() == "one two" and again:can_undo("will"))
  again:undo("will")
  assert(again:body() == "one")
end

return Example
