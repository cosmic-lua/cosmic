--- Worked examples for [`cosmic.highlight`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Highlight = require("cosmic.highlight")
local Html = require("cosmic.html")

local record Example end

--- A program's text for a page: each part in an element whose class is its kind, and the rest escaped.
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

--- A file's language is found by its name, and one that is not read stays plain.
function Example.language()
  local language = Highlight.language("notes/today.md")
  print(language)
  assert(language == "markdown" and Highlight.language("photo.png") == nil)
end

--- For a terminal, each part is in one of the colors of the terminal's theme.
function Example.terminal()
  local colored = Highlight.terminal('{"a": 1}', "json")
  print(colored)
  assert(colored == '{"a": \27[36m1\27[0m}')
end

return Example
