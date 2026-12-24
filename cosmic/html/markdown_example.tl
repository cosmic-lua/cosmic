--- Worked examples for [`cosmic.html.markdown`], shown by `cosmic docs` and run by
--- `cosmic test`.

local HtmlMarkdown = require("cosmic.html.markdown")
local HtmlTree = require("cosmic.html.tree")

local record Example
end

--- The main part of a page, without its menus, for a program or a model that reads it.
function Example.write()
  local page = assert(HtmlTree.read([[<nav><a href=/>Home</a></nav>
    <main><h1>Prices</h1><p>See the <a href="old">old ones</a>.
    <table><tr><th>Tea<th>Cost<tr><td>Green<td>*4*</table></main>]]))
  local main = HtmlTree.elements(page, "main")[1]!
  local text = HtmlMarkdown.write(main, { base = "https://example.com/shop/" })
  print(text)
  assert(text == [[
# Prices

See the [old ones](https://example.com/shop/old).

| Tea | Cost |
| --- | --- |
| Green | \*4\* |]])
end

return Example
