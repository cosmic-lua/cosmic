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
  "](javascript:a)", "](http://a.b 't')", "](b 't\"x=y')", "[](a\\*\\*\0)", "[a](javascript:a)", "(", ")", "![", "<", ">", "</p>", "<script>", "<a href='", "<http://a.b/>", "<x@y.z>",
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

--- Why a run of text in `node`, or a node's place, is wrong in `source`, the text of its block, or nil. `from` is the
--- offset that the next run may start at.
local function misplaced(source: string, node: Markdown.Node, from: integer): string?, integer
  local stop = node.offset + node.length
  if node.offset < 1 or stop - 1 > #source + 1 then
    return node.kind .. " is outside of its block", from
  end
  if node.kind == "text" then
    local text = node.text or ""
    if node.offset < from then
      return ("%q at %d is not after the run ahead of it"):format(text, node.offset), from
    end
    local there = source:sub(node.offset, stop - 1)
    if #text == node.length and text:gsub("[\r\n\t]", " ") ~= there:gsub("[\r\n\t]", " ") then
      return ("%q stands for %q"):format(text, there), from
    end
    if #text ~= node.length and there:find("^[ \t]*$") == nil and there:find("^&%l+;$") == nil and
        there:find("[%z\r\\]") == nil then
      return ("%q stands as a whole for %q"):format(text, there), from
    end
    return nil, stop
  end
  for _, kid in ipairs(node.kids) do
    if kid.offset < node.offset or kid.offset + kid.length > stop then
      return kid.kind .. " is outside of its " .. node.kind, from
    end
    local why: string?
    why, from = misplaced(source, kid, from)
    if why ~= nil then return why, from end
  end
  return nil, from
end

local function fuzz_a_run_of_text_says_its_bytes_in_the_source(): Fuzz.Target
  return Fuzz.target({ name = "markdown places", gen = gen_text, check = function(input: string): boolean, string
    local past = 1
    for _, block in ipairs(Markdown.read(input).blocks) do
      if block.offset < past then return false, "a block begins in the one before" end
      Fuzz.label(block.node.kind)
      local size = block.node.offset + block.node.length - 1
      past = block.offset + size
      local why = misplaced(input:sub(block.offset, past - 1), block.node, 1)
      if why ~= nil then return false, why end
    end
    return true, ""
  end, requires = { "paragraph", "list", "code_block", "quote", "heading" } })
end

--- A text and what it was before one change, as one string with a mark between.
local function gen_change(src: Fuzz.Source): string
  -- Blank lines ahead, and blocks behind the change that can stay as they were.
  local ahead, behind = if src:int(0, 3) == 0 then "\n\n" else "" end, if src:int(0, 1) == 0 then "\n\nx\n\ny\n\nz\n" else "" end
  local whole, from, to = ahead .. gen_text(src) .. behind, 0, 0
  if src:int(0, 2) > 0 then return whole .. "\1" .. whole .. gen_text(src) end
  from = src:int(0, #whole)
  to = src:int(from, #whole)
  return whole .. "\1" .. whole:sub(1, from) .. gen_text(src) .. whole:sub(to + 1)
end

--- All that a document says of its blocks, as text.
local function dump(document: Markdown.Document): string
  local out: mut {string} = {}
  local function add(node: Markdown.Node)
    table.insert(out, ("%s %d %d %q %s %q %q %q %q %s %s %s %s %s ("):format(node.kind, node.offset, node.length, node.text or "-",
      tostring(node.level), node.language or "-", node.info or "-", node.dest or "-", node.title or "-", tostring(node.start),
      tostring(node.align), tostring(node.head), tostring(node.open), tostring(node.tight)))
    for _, kid in ipairs(node.kids) do
      add(kid)
    end
    table.insert(out, ")")
  end
  for _, block in ipairs(document.blocks) do
    table.insert(out, "\n" .. tostring(block.offset) .. " ")
    add(block.node)
  end
  return table.concat(out)
end

local function fuzz_a_text_read_on_is_as_one_read_whole(): Fuzz.Target
  return Fuzz.target({ name = "markdown read on", gen = gen_change, check = function(input: string): boolean, string
    local cut = input:find("\1", 1, true) or (#input + 1)
    local old, new = input:sub(1, cut - 1), input:sub(cut + 1)
    local before = Markdown.read(old)
    local on, whole = Markdown.read(new, before), Markdown.read(new)
    if on.text ~= new or dump(on) ~= dump(whole) then return false, "a different document" end
    if dump(Markdown.read(old, on)) ~= dump(before) then
      return false, "a different document on the way back"
    end
    Fuzz.label(if #on.blocks > 1 and #before.blocks > 1 and on.blocks[1]!.node == before.blocks[1]!.node then "kept" else "read again" end)
    return true, ""
  end, requires = { "kept", "read again" } })
end
