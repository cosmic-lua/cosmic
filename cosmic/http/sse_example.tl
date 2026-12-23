--- Worked examples for [`cosmic.http.sse`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Sse = require("cosmic.http.sse")

local record Example
  format: function()
end

--- An event written for the wire: a data line for every line of the text,
--- so text from a user cannot start a field or end the event.
function Example.format()
  local wire = Sse.format({ event = "note", id = "7", data = "line one\nevent: forged" })
  print(wire)
  assert(wire == "event: note\nid: 7\ndata: line one\ndata: event: forged\n\n")
end

return Example
