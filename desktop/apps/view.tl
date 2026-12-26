--- What shows a file: a picture, a text in color, or Markdown as a page. The desktop opens it with the path of the file. It is the
--- desktop's own; as apps/view.tl among your files it is yours, and yours shows each file that you open: type
--- `edit apps/view.tl`, change it, and save. Remove that file, and this one is back.
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Mime = require("cosmic.mime")
local Ui = require("cosmic.ui")
local Url = require("cosmic.url")

--- How much of a text it shows: a window holds no more than a few megabytes.
local MOST <const> = 1 << 20

local path = ... or ""

--- Opens what a link of the file leads to, `to`: a site, or a file, whose place is told from this one.
local function follow(to: string)
  if to:find("^https?:") ~= nil then return Ui.open(to) end
  if to:find("^%w+:") ~= nil or to:sub(1, 1) == "#" then return end
  local parts = Url.parse(Url.resolve("http://-/" .. Url.escape(path):gsub("%%2F", "/"), to))
  if parts == nil then return end
  local file = Url.unescape(parts.path)
  if file ~= nil then Ui.open("." .. file) end
end

Ui.run{
  title = path,
  draw = function(): Ui.Node
    if path == "" then return Ui.text("This shows a file: open one in Files.", "soft") end
    local bytes, why = Fs.read(path)
    if bytes == nil then return Ui.text(why.message, "bad") end
    if (Mime.sniff(bytes) or Mime.of(path)):find("^image/") ~= nil then
      local info = Image.info(bytes)
      local about = if info ~= nil then ("%d × %d, %s"):format(info.width, info.height, info.format) else "" end
      return Ui.column{ Ui.image(path, path), Ui.text(about, "soft") }
    end
    local text = bytes:sub(1, MOST)
    local shown = if path:lower():find("%.md$") ~= nil then Ui.markdown(text, follow) else Ui.code(text, path) end
    if #bytes == #text then return shown end
    return Ui.column{ shown, Ui.text(("The rest is not shown: the file has %d bytes."):format(#bytes), "soft") }
  end,
}
