--- The work of [`cosmic.html.markdown`], held to a ratio: four times the page costs about four times as much. A quadratic
--- form costs about sixteen times.
local HtmlMarkdown = require("cosmic.html.markdown")
local HtmlTree = require("cosmic.html.tree")
local Speed = require("lang.speed")
local Test = require("cosmic.test")

Test.policy{}

--- Pages by name, each of a size in proportion to `n`. An element that is left open is made again in each paragraph, with
--- all its attributes.
local function pages(n: integer): {string: string}
  return {
    ["a link made again"] = "<p><a href='" .. ("a/"):rep(n * 5) .. "'>" .. ("<p>b"):rep(n),
    ["a class made again"] = "<pre><p><b class='" .. ("a "):rep(n * 5) .. "'>" .. ("<p><img>"):rep(n) .. "x</pre>",
    ["a class made again in each block"] = "<p><b class='" .. ("a "):rep(n * 5) .. "'>" .. ("<pre>a</pre>"):rep(n),
  }
end

local function test_a_page_is_written_in_linear_work()
  local small, large = pages(100), pages(400)
  for name, text in pairs(small) do
    local page, longer = assert(HtmlTree.read(text)), assert(HtmlTree.read(large[name]!))
    local ok, why = Speed.within(function()
      local _ = HtmlMarkdown.write(page, { base = "http://e.com/" })
    end, function()
      local _ = HtmlMarkdown.write(longer, { base = "http://e.com/" })
    end, 6)
    assert(ok, "four times " .. name .. " cost more than six times as much: " .. why)
  end
end
