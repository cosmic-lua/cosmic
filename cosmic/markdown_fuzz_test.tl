--- Fuzz properties for [`cosmic.markdown`]: what it writes for any text is read back by [`cosmic.html.tree`] as a browser
--- would read it, and holds only the elements and attributes the module writes, no more markup than that, and no URL
--- that could run script.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Html = require("cosmic.html")
local HtmlTree = require("cosmic.html.tree")
local Markdown = require("cosmic.markdown")
local Test = require("cosmic.test")

Test.policy{}

--- What opens or ends a construct, and what markup would need to get out of one.
local TOKENS <const> = { "# ", "## ", "#", "`", "``", "```", "```js\n", "~~~", "*", "**", "_", "__", "~~", "[", "]", "](",
  "](javascript:a)", "](http://a.b 't')", "](b 't\"x=y')", "[a](javascript:a)", "(", ")", "![", "<", ">", "</p>", "<script>", "<a href='", "<http://a.b/>", "<x@y.z>",
  "javascript:", "data:", "&", "&lt;", "&#106;", "\\", "\"", "'", "> ", "- ", "* ", "1. ", "7) ", "\n", "\n\n", "|", "| a | b |\n",
  "|---|:-:|\n", "\n<details>\n", "<details open><summary>", "</summary>\n", "\n</details>\n", "---", "===", "    ", "\t", " ", "  \n", "a", "b c", "=", "2026-12-25T18:11:05", "-08:00", ".5Z", "\0", "\r\n", "\xc3\xa9", "\xff", "\xc2\xa0" }

local function gen_text(src: Fuzz.Source): string
  local parts: mut {string} = {}
  while Fuzz.more(src, #parts, 40) do
    parts[#parts + 1] = if src:int(0, 9) == 0 then Fuzz.bytes(src, 3) else Fuzz.pick(src, TOKENS) end
  end
  return table.concat(parts)
end

--- The attributes the module writes on each element it writes.
local WRITTEN <const>: {string: {string: boolean}} = {
  p = {}, h1 = {}, h2 = {}, h3 = {}, h4 = {}, h5 = {}, h6 = {}, blockquote = {}, ul = {}, ol = { start = true }, li = {}, hr = {}, br = {},
  pre = {}, code = { class = true }, em = {}, strong = {}, del = {}, a = { href = true, title = true, rel = true },
  details = { open = true }, summary = {}, time = { datetime = true },
  table = {}, thead = {}, tbody = {}, tr = {}, th = { class = true, align = true }, td = { class = true, align = true },
}

--- The schemes that [`Html.href`] lets through.
local SCHEMES <const>: {string: boolean} = { http = true, https = true, mailto = true }

--- Why `out`, which `Markdown` wrote, is not only its own markup, or nil.
local function foreign(out: string): string?
  local tree = assert(HtmlTree.read(out, { inside = "div" }))
  local elements = HtmlTree.elements(tree)
  for _, element in ipairs(elements) do
    local allowed = WRITTEN[element.name]
    if allowed == nil then return "an element <" .. element.name .. ">" end
    Fuzz.label(element.name)
    for name, value in pairs(element.attributes) do
      if allowed[name] == nil then
        return "an attribute " .. name .. " on <" .. element.name .. ">"
      end
      if name == "href" and value ~= "about:invalid" then
        local scheme = value:lower():match("^[%c%s]*([%w+.-]+):")
        if scheme ~= nil and SCHEMES[scheme] == nil then return "the URL " .. value end
      end
    end
  end
  -- Each start tag is one element: a browser moved, closed or added none.
  local _, tags = out:gsub("<%a", "")
  if tags ~= #elements then return ("%d start tags read as %d elements"):format(tags, #elements) end
  return nil
end

local function holds(write: function(string): Html.SafeHtml): function(string): boolean, string
  return function(input: string): boolean, string
    local out = Html.raw(write(input))
    local why = foreign(out)
    if why ~= nil then return false, why .. " in " .. out end
    return true, ""
  end
end

local function fuzz_a_text_is_written_as_the_markup_of_the_module_alone(): Fuzz.Target
  return Fuzz.target({ name = "markdown markup", gen = gen_text, check = holds(Markdown.html), requires = { "a", "code", "li", "blockquote", "strong" } })
end

local function fuzz_a_line_is_written_as_the_markup_of_the_module_alone(): Fuzz.Target
  return Fuzz.target({ name = "markdown inline markup", gen = gen_text, check = holds(Markdown.inline), requires = { "a", "code", "strong" } })
end
