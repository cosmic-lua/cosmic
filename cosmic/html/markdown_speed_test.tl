--- The work of [`cosmic.html.markdown`], held to a ratio: four times the page costs about four times as much. A quadratic
--- form costs about sixteen times. A look at a long attribute is C that allocates nothing, so its CPU time is held
--- ([`lang.cpu_time`]).
local CpuTime = require("lang.cpu_time")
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

--- An attribute far over the longest one read costs nothing where it is made again.
local function test_a_very_long_attribute_made_again_is_not_read()
  local function long_pages(n: integer): {string: string}
    return {
      ["a link"] = "<p><a href='" .. ("a/"):rep(n * 50) .. "'>" .. ("<p>b"):rep(n),
      ["a class"] = "<pre><p><b class='" .. ("a "):rep(n * 50) .. "'>" .. ("<p><img>"):rep(n) .. "x</pre>",
    }
  end
  local small, large = long_pages(1000), long_pages(4000)
  for name, text in pairs(small) do
    local page, longer = assert(HtmlTree.read(text)), assert(HtmlTree.read(large[name]!))
    local ok, why = CpuTime.within(function()
      local _ = HtmlMarkdown.write(page)
    end, function()
      local _ = HtmlMarkdown.write(longer)
    end, 8)
    assert(ok, "four times " .. name .. " cost more than eight times as much: " .. why)
  end
end
