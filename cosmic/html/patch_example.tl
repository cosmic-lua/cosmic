--- Worked examples for [`cosmic.html.patch`], shown by `cosmic docs` and run by `cosmic test`.

local Html = require("cosmic.html")
local HtmlPatch = require("cosmic.html.patch")
local Json = require("cosmic.json")
local Markdown = require("cosmic.markdown")

local record Example
end

--- A page shows a text that grows. Only the blocks that are new are written again, and only the new words are sent.
function Example.changes()
  local written: mut {Markdown.Node: Html.SafeHtml} = {}
  local function pieces(page: Markdown.Document): {Html.SafeHtml}
    local out: mut {Html.SafeHtml} = {}
    for i, block in ipairs(page.blocks) do
      local html = written[block.node] or Markdown.write(block.node)
      written[block.node] = html
      out[i] = html
    end
    return out
  end
  local before = Markdown.read("# Tea\n\nIt is")
  local after = Markdown.read("# Tea\n\nIt is hot.", before)
  local text = assert(Json.encode_any(HtmlPatch.changes(pieces(before), pieces(after))))
  print(text)
  assert(text == '[{"from":5,"gone":0,"path":[1,0],"text":" hot."}]')
end

return Example
