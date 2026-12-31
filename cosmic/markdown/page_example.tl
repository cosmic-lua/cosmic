--- Worked examples for [`cosmic.markdown.page`], shown by `cosmic docs` and run by
--- `cosmic test`.

local Html = require("cosmic.html")
local Markdown = require("cosmic.markdown")
local Page = require("cosmic.markdown.page")

local record Example end

--- A selection on the page becomes a range of the text, and the range is found on the page again.
function Example.select()
  local text = "One *two* three"
  local page = Page.read(text)
  assert(page.blocks[1]!.shown == "One two three\n")
  local from, size = page:source({ block = 1, offset = 5 }, { block = 1, offset = 11 })
  assert(text:sub(from!, from! + size! - 1) == "two* th")
  local first, past = page:shown(from!, size!)
  assert(first!.offset == 5 and past!.offset == 11)
end

--- After an edit, only the changed blocks are new tables.
function Example.edit()
  local before = Page.read("# Tea\n\nIt is.\n\nThe end.")
  local after = Page.read("# Tea\n\nIt is hot.\n\nThe end.", before)
  assert(after.blocks[1] == before.blocks[1] and after.blocks[3] == before.blocks[3])
  assert(Html.raw(after.blocks[2]!.html) == "<p>It is hot.</p>\n")
end

--- A picture stands for its whole link. It is one letter of the shown text.
function Example.picture()
  local text = "a ![b](c.png)"
  local page = Page.read(text, nil, function(node: Markdown.Node): {Markdown.Piece}?
    if node.kind ~= "link" then return nil end
    return { { html = Html.trust('<img src="c.png">'), node = node } }
  end)
  local from, size = page:source({ block = 1, offset = 3 }, { block = 1, offset = 6 })
  assert(text:sub(from!, from! + size! - 1) == "![b](c.png)")
end

return Example
