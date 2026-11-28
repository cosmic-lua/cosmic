--- Worked examples for [`cosmic.markdown`], shown by `cosmic docs` and run by
--- `cosmic test`.

local Html = require("cosmic.html")
local Markdown = require("cosmic.markdown")

local record Example end

--- Markdown becomes HTML. Raw HTML in the text is shown, not run.
function Example.html()
  local out = Html.raw(Markdown.html("# Hi\n\nSome *text* and <b>markup</b>."))
  print(out)
  assert(out == "<h1>Hi</h1>\n<p>Some <em>text</em> and &lt;b&gt;markup&lt;/b&gt;.</p>\n")
end

--- A link with a scheme that could run code gets a harmless target.
function Example.links()
  local out = Html.raw(Markdown.inline("[x](javascript:alert(1))"))
  assert(out:find("about:invalid", 1, true) ~= nil)
  assert(out:find("javascript", 1, true) == nil)
end

return Example
