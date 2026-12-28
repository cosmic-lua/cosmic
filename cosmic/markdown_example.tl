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

--- A function writes each run of text with its place in the source, and a block of code called `chart` in its own way.
function Example.write()
  local text = "Up *10* %\n\n```chart\n1 2\n```"
  local out: mut {string} = {}
  for _, block in ipairs(Markdown.read(text).blocks) do
    local function draw(node: Markdown.Node, usual: function(node: Markdown.Node): Html.SafeHtml): Html.SafeHtml
      if node.language == "chart" then
        return Html.escape("(a chart of " .. (node.text or ""):gsub("\n", "") .. ")")
      end
      if node.kind ~= "text" then return usual(node) end
      local place = tostring(block.offset + node.offset - 1)
      return Html.trust('<span data-at="' .. place .. '">' .. Html.raw(usual(node)) .. "</span>")
    end
    out[#out + 1] = Html.raw(Markdown.write(block.node, draw))
  end
  assert(table.concat(out) == '<p><span data-at="1">Up </span><em><span data-at="5">10</span></em>' ..
      '<span data-at="8"> %</span></p>\n(a chart of 1 2)')
end

return Example
