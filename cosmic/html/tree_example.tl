--- Worked examples for [`cosmic.html.tree`], shown by `cosmic docs` and run by
--- `cosmic test`.

local HtmlTree = require("cosmic.html.tree")

local record Example
end

--- The links of a page, with the words a person sees in each.
function Example.elements()
  local page = assert(HtmlTree.read('<p>See <a href="/docs">the <b>docs</b></a>, or <a name=here>stay</a>.'))
  for _, link in ipairs(HtmlTree.elements(page, "a")) do
    local target = link.attributes["href"]
    if target ~= nil then print(target, HtmlTree.text(link)) end -- /docs  the docs
  end
  assert(#HtmlTree.elements(page, "a") == 2)
end

--- The plain text of an HTML mail: style and script contents are left out, and paragraphs are separated.
function Example.text()
  local mail = "<style>p { color: red }</style><p>Hello,<p>Your order\n  has <b>shipped</b>.<br>Thanks"
  local shown = HtmlTree.text(assert(HtmlTree.read(mail)))
  print(shown)
  assert(shown == "Hello,\n\nYour order has shipped.\nThanks")
end

--- A fragment is read as the contents of its container element. Read as a full page, a row outside a table is only
--- text.
function Example.read()
  local rows = "<tr><td>1<td>2<tr><td>3"
  local piece = assert(HtmlTree.read(rows, { inside = "tbody" }))
  print(#piece.children, HtmlTree.text(piece)) -- 2  1<tab>2<line feed>3
  assert(#piece.children == 2 and HtmlTree.text(piece) == "1\t2\n3")
  assert(HtmlTree.text(assert(HtmlTree.read(rows))) == "123")
end

return Example
