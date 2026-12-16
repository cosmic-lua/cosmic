--- [`internal.build.fix.rewrites`]'s edits, told in a text the build holds with splices put in, moved back to the file's
--- text: the places and the lines and columns told.
local FixRewrites = require("internal.build.fix.rewrites")
local type RecordCalls = require("internal.build.syntax_record_calls")
local type Rewrite = require("lang.rewrite")
local Test = require("cosmic.test")

Test.policy{}

--- An edit of `length` bytes at `offset`, which wraps its place in parentheses.
local function wrap(offset: integer, length: integer): Rewrite.Edit
  return { code = "c", y = 0, x = 0, offset = offset, length = length, before = "(", after = ")" }
end

local function test_edits_move_back_past_the_splices_and_those_in_a_splice_are_left_out()
  -- "ab\ncd(X)e" spliced from "ab\ncd()e": "X" is put after byte 6, the "(".
  local text = "ab\ncd()e"
  local splices: {RecordCalls.Splice} = { { at = 6, text = "X" } }
  local edits = FixRewrites.unspliced(text, { wrap(9, 1), wrap(7, 1), wrap(4, 2), wrap(6, 3) }, splices)
  -- the "e" past the splice is byte 8 of the file, on line 2 at column 5; the "X" and the place across it have none
  assert(#edits == 2, tostring(#edits))
  local moved, kept = edits[1]!, edits[2]!
  assert(moved.offset == 8 and moved.y == 2 and moved.x == 5, tostring(moved.offset) .. " " .. tostring(moved.x))
  assert(kept.offset == 4 and kept.length == 2 and kept.y == 2 and kept.x == 1, tostring(kept.offset))
  -- with no splices the edits are as given
  local given = { wrap(2, 1) }
  assert(FixRewrites.unspliced(text, given, {}) == given)
end
