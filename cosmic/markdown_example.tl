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

--- A text that grows is read on from what was read before, and only a block with a new node has to be drawn again.
function Example.read()
  local text = "# Log\n\nFirst line.\n"
  local before = Markdown.read(text)
  local after = Markdown.read(text .. "\nSecond line.\n", before)
  assert(#after.blocks == 3)
  assert(after.blocks[2]!.node == before.blocks[2]!.node)
  assert(after.blocks[3]!.offset == #text + 2)
end

--- A function shows a block of code called `chart` in its own way.
function Example.write()
  local function draw(node: Markdown.Node): {Markdown.Piece}?
    if node.language ~= "chart" then return nil end
    return { { html = Html.escape("(a chart of " .. (node.text or ""):gsub("\n", "") .. ")") } }
  end
  local block = Markdown.read("```chart\n1 2\n```").blocks[1]!
  assert(Html.raw(Markdown.write(block.node, draw)) == "(a chart of 1 2)")
end

return Example
