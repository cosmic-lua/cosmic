--- Worked examples for [`cosmic.highlight`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs it like any other test. See doc/design.md's `examples` table.

local Highlight = require("cosmic.highlight")
local Html = require("cosmic.html")

local record Example end

--- Highlights code for a page: each span goes in an element whose class is its kind, and the rest is escaped.
function Example.spans()
  local text = "return a < 1 -- small"
  local parts: mut {Html.SafeHtml} = {}
  local at = 1
  for _, span in ipairs(Highlight.spans(text, "teal")) do
    parts[#parts + 1] = Html.escape(text:sub(at, span.offset - 1))
    at = span.offset + span.length
    parts[#parts + 1] = Html.trust("<i class=" .. span.kind .. ">")
    parts[#parts + 1] = Html.escape(text:sub(span.offset, at - 1))
    parts[#parts + 1] = Html.trust("</i>")
  end
  parts[#parts + 1] = Html.escape(text:sub(at))
  local markup = Html.raw(Html.concat(parts))
  print(markup)
  assert(markup == "<i class=keyword>return</i> a <i class=operator>&lt;</i> <i class=number>1</i> <i class=comment>-- small</i>")
end

--- Detects a file's language from its name; unsupported files stay plain.
function Example.language()
  local language = Highlight.language("notes/today.md")
  print(language)
  assert(language == "markdown" and Highlight.language("photo.png") == nil)
end

--- Colors code for a terminal using the terminal's theme.
function Example.terminal()
  local colored = Highlight.terminal('{"a": 1}', "json")
  print(colored)
  assert(colored == '{"a": \27[36m1\27[0m}')
end

return Example
