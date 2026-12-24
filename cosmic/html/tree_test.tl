--- What [`cosmic.html.tree`] gives of a page beside the tree the standard asks for: its text, its elements, and its limits.
local Bench = require("cosmic.bench")
local Fuzz = require("cosmic.fuzz")
local Html = require("cosmic.html")
local HtmlTree = require("cosmic.html.tree")

local function text_of(page: string): string
  return HtmlTree.text(assert(HtmlTree.read(page)))
end

local function test_text_is_what_a_page_shows()
  local cases: {{string}} = {
    { "<p>One\n  two <b>bold</b>words<p> Three ", "One two boldwords\n\nThree" },
    { "a <b> b </b> c", "a b c" },
    { "a<br>b<br><br>c<br>", "a\nb\n\nc" },
    { "<p>a<br></p><p>b</p>", "a\n\nb" },
    { "<div><div>a</div></div> <div>b</div>", "a\nb" },
    { "<ul><li>a<li>b</ul>c", "a\nb\nc" },
    { "<table><tr><td>a<td>b<tr><td><td>c</table>", "a\tb\n\tc" },
    { "<table><tr><td>a<td><p>b</table>", "a\n\nb" },
    { "x<pre>\n  a\n\n   b\n</pre>y", "x\n  a\n\n   b\ny" },
    { "<title>t</title><style>s</style><script>s</script>shown<template>t</template><iframe>f</iframe>", "shown" },
    { "<noscript>a</noscript><!-- c --><svg><text>b</text></svg>", "ab" },
    { "1 &lt; 2 &amp;amp; caf&eacute;", "1 < 2 &amp; caf\u{E9}" },
    { "a<div hidden>b</div>c<svg><title>t</title><desc>d</desc></svg><video>v</video>", "ac" },
    { "x<datalist><option>o</datalist><noframes>f</noframes><math><mi>y</mi><annotation>t</annotation><annotation-xml><ci>y</ci></annotation-xml></math>", "xy" },
    { "<textarea>\na  b\n c</textarea>", "a  b\n c" },
    { "", "" }, { " \n ", "" },
  }
  for _, case in ipairs(cases) do
    local got = text_of(case[1]!)
    assert(got == case[2], ("%q: %q"):format(case[1], got))
  end
end

local function test_text_of_what_a_page_hides_is_given_when_asked()
  local page = assert(HtmlTree.read("<title> A  title </title><script> a <b>\n</script><style></style>"))
  local function only(name: string): string
    return HtmlTree.text(HtmlTree.elements(page, name)[1]!)
  end
  assert(only("title") == "A title")
  assert(only("script") == " a <b>\n")
  assert(only("style") == "")
  local split = assert(HtmlTree.read("<svg><style>a<!--c-->b</style></svg>"))
  assert(HtmlTree.text(HtmlTree.elements(split, "style")[1]!) == "ab")
end

local function test_elements_come_in_order()
  local page = assert(HtmlTree.read("<div id=1><p id=2><b id=3></b></p></div><p id=4><template><i id=5></template>"))
  local ids: mut {string} = {}
  for _, element in ipairs(HtmlTree.elements(page)) do
    local id = element.attributes["id"]
    ids[#ids + 1] = element.name .. (id or "")
  end
  assert(table.concat(ids, " ") == "html head body div1 p2 b3 p4 template i5", table.concat(ids, " "))
  assert(#HtmlTree.elements(page, "p") == 2)
  local div = HtmlTree.elements(page, "div")[1]!
  assert(#HtmlTree.elements(div, "div") == 0 and #HtmlTree.elements(div) == 2)
end

--- Two places html5lib's cases leave open, which a comparison with Chromium showed.
local function test_an_end_tag_where_there_is_nothing_to_close()
  local late = assert(HtmlTree.read("</p><!DOCTYPE html>"))
  assert(#late.children == 1 and late.children[1]!.kind == "element", "a document type after a tag is dropped")
  -- The end tag in <svg> reaches the <b> ahead of it, though the text is not a page.
  local piece = assert(HtmlTree.read("<b><svg></b>x", { inside = "svg g" }))
  assert(#piece.children == 2 and piece.children[2]!.kind == "text")
end

--- What a piece of a page is inside of is named as a tag is, whatever its case.
local function test_inside_names_an_element()
  local function first(text: string, inside: string): string
    local node = assert(HtmlTree.read(text, { inside = inside })).children[1]!
    return if node.kind == "element" then node.namespace .. " " .. node.name else node.kind end
  end
  assert(first("<td>1", "tr") == "html td" and first("<td>1", "TR") == "html td" and first("<td>1", "div") == "text")
  assert(first("<circle/>", "svg") == "svg circle" and first("<circle/>", "svg g") == "svg circle")
  assert(first("<p>", "svg foreignobject") == "html p" and first("<lineargradient/>", "SVG g") == "svg linearGradient")
  assert(first("<mi>", "math") == "math mi" and first("<form>x", "form") == "text" and first("x", "o:p") == "text")
  for _, wrong in ipairs({ "", "<tr>", "xml a", "svg ", "a b c" }) do
    local ok, why = pcall(HtmlTree.read, "x", { inside = wrong })
    assert(not ok and tostring(why):find("not the name of an element", 1, true) ~= nil, wrong)
  end
end

--- An end tag of HTML closes nothing past an `<annotation-xml>`.
local function test_math_holds_an_end_tag()
  local page = assert(HtmlTree.read("<div><math><annotation-xml encoding=text/html></div>x"))
  assert(#HtmlTree.elements(page, "annotation-xml")[1]!.children == 1)
end

local function test_a_byte_order_mark_is_dropped()
  assert(text_of("\u{FEFF}a") == "a")
end

--- A page in quirks mode keeps a table in the paragraph ahead of it.
local function test_an_old_document_type_keeps_a_table_in_its_paragraph()
  for doctype, inside in pairs({
      ["<!DOCTYPE html>"] = false, [""] = true, ["<!doctype>"] = true, ["<!DOCTYPE htm>"] = true,
      ['<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">'] = true,
      ['<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN">'] = true,
      ['<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN" "http://www.w3.org/TR/html4/loose.dtd">'] = false,
      ['<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd">'] = false,
      ['<!DOCTYPE html PUBLIC "HTML">'] = true,
      ['<!DOCTYPE html SYSTEM "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd">'] = true,
  }) do
    local paragraph = HtmlTree.elements(assert(HtmlTree.read(doctype .. "<p><table>")), "p")[1]!
    assert((#HtmlTree.elements(paragraph, "table") == 1) == inside, doctype)
  end
end

--- Texts that make the standard's rules do far more work than their length: each is refused, soon.
local function test_a_text_made_to_be_slow_is_refused()
  local fonts: mut {string} = {}
  for i = 1, 4000 do
    fonts[i] = "<font a=" .. tostring(i) .. ">"
  end
  local many = table.concat(fonts)
  for name, text in pairs({
      ["formatting elements opened again"] = "<p>" .. many .. ("<p>x"):rep(4000),
      ["a search through deep elements"] = "<p><object>" .. ("<div>"):rep(30000),
      ["elements made again"] = "<p>" .. table.concat(fonts, "", 1, 25) .. ("<p>x"):rep(5000),
      ["misnested"] = many .. ("<div>"):rep(4000) .. ("</font>"):rep(4000),
  }) do
    local page, why = HtmlTree.read(text)
    assert(page == nil and tostring(why):find("too much work", 1, true) ~= nil, name)
  end
end

--- Reading `text` is refused for its work.
local function assert_too_slow(text: string)
  local page, why = HtmlTree.read(text)
  assert(page == nil and tostring(why):find("too much work", 1, true) ~= nil)
end

--- A name or a value of 256 bytes and more takes steps for its length, here and in the two tests below.
local function test_long_values_made_to_be_slow_are_refused()
  local fonts: mut {string} = {}
  for i = 1, 2200 do
    fonts[i] = ("<font a=%s%04d>"):format(("a"):rep(252), i)
  end
  assert_too_slow(table.concat(fonts))
end

local function test_long_names_of_attributes_made_to_be_slow_are_refused()
  local fonts: mut {string} = {}
  for i = 1, 2200 do
    fonts[i] = ("<font %s=%d>"):format(("a"):rep(256), i)
  end
  assert_too_slow(table.concat(fonts))
end

--- Each end tag passes the open elements twice: by the rules of SVG, and then by those of HTML.
local function test_long_names_of_elements_made_to_be_slow_are_refused()
  local tags: mut {string} = { "<svg>" }
  for i = 1, 4800 do
    tags[#tags + 1] = (if i <= 3600 then "<%s%04d>" else "</%s%04d>" end):format(("a"):rep(252), i)
  end
  assert_too_slow(table.concat(tags))
end

--- A long name costs an end tag nothing: this took minutes when each compared the name again.
local function test_long_names_in_svg_are_read()
  local text = "<svg>" .. ("<" .. ("a"):rep(100000) .. ">"):rep(5) .. ("</x>"):rep(125000)
  assert(#HtmlTree.elements(assert(HtmlTree.read(text))) == 9)
end

--- Honest texts of awkward shapes are read.
local function test_a_deep_or_a_wide_page_is_read()
  local deep = assert(HtmlTree.read(("<div>"):rep(20000) .. "x"))
  assert(#HtmlTree.elements(deep, "div") == 20000 and HtmlTree.text(deep) == "x")
  assert(#HtmlTree.text(assert(HtmlTree.read("<table>" .. ("a</x>"):rep(50000)))) == 50000)
  assert(#HtmlTree.elements(assert(HtmlTree.read(("<table><tr>a<td>b</table>"):rep(5000))), "table") == 5000)
end

--- Tags that the rules treat apart, and text.
local PIECES <const>: {string} = {
  "<a>", "</a>", "<b>", "</b>", "<b x=1>", "<nobr>", "</nobr>", "<font>", "</font>", "<p>", "</p>", "<div>", "</div>", "<li>",
  "<ul>", "</ul>", "<dd>", "<h1>", "</h2>", "<button>", "</button>", "<form>", "</form>", "<table>", "</table>", "<caption>",
  "<colgroup>", "<col>", "<tbody>", "</tbody>", "<tr>", "</tr>", "<td>", "</td>", "<select>", "</select>", "<option>",
  "<optgroup>", "<input>", "<input type=hidden>", "<hr>", "<template>", "</template>", "<object>", "</object>", "<svg>",
  "</svg>", "<math>", "<mi>", "<annotation-xml>", "<annotation-xml encoding=text/html>", "<foreignObject>", "<desc>",
  "<title>", "</title>", "<script>", "</script>", "<textarea>", "<plaintext>", "<html y=1>", "<head>", "</head>",
  "<body z=1>", "</body>", "</html>", "<frameset>", "</frameset>", "<frame>", "<noframes>", "<noscript>", "</noscript>",
  "<br>", "</br>", "<image>", "<ruby>", "<rt>", "<rtc>", "<pre>", "\n", " ", "x", "\0", "<!-- c -->", "<?a b>", "<!DOCTYPE html>",
  "<![CDATA[ y ]]>", "<meta>", "<x-y>", "</x-y>", "</z>",
}

--- What must hold of a tree, whatever the text: each element stands in one place, no two texts stand side by side, and no
--- text is empty.
local function fault_of(document: HtmlTree.Document): string?
  local seen: mut {HtmlTree.Element: boolean} = {}
  local rest: mut {HtmlTree.Element | HtmlTree.Document} = { document }
  while true do
    local holder = table.remove(rest)
    if holder == nil then return nil end
    local after_text = false
    for _, child in ipairs(holder.children) do
      if child.kind == "element" then
        if seen[child] == true then return "an element in two places" end
        seen[child] = true
        rest[#rest + 1] = child
      end
      if child.kind == "text" and child.text == "" then return "an empty text" end
      if child.kind == "text" and after_text then return "two texts side by side" end
      after_text = child.kind == "text"
    end
  end
end

local function fuzz_any_text_makes_a_page(): Fuzz.Target
  return Fuzz.target({
    name = "html tree of any text",
    gen = function(src: Fuzz.Source): string
      local parts: mut {string} = {}
      while Fuzz.more(src, #parts, 60) do
        parts[#parts + 1] = if src:int(0, 19) == 0 then Fuzz.bytes(src, 4) else Fuzz.pick(src, PIECES) end
      end
      return table.concat(parts)
    end,
    check = function(input: string): boolean, string
      local insides: {string} = { "", "div", "table", "tr", "select", "template", "svg desc", "math mi", "svg g", "html" }
      for _, inside in ipairs(insides) do
        local page, why = HtmlTree.read(input, { inside = if inside == "" then nil else inside end })
        if page == nil then return false, tostring(why) end
        local fault = fault_of(page)
        if fault ~= nil then return false, inside .. ": " .. fault end
        HtmlTree.text(page)
        if inside == "" then
          local html = HtmlTree.elements(page)[1]
          if html == nil or html.name ~= "html" then return false, "no <html>" end
          local held: mut {string: integer} = {}
          for _, child in ipairs(html.children) do
            if child.kind == "element" then held[child.name] = (held[child.name] or 0) + 1 end
          end
          if held["head"] ~= 1 then return false, "not one <head>" end
          if (held["body"] or 0) + (held["frameset"] or 0) < 1 then return false, "no <body>" end
        end
      end
      return true, ""
    end,
  })
end

--- Text escaped into a page is the text the page shows.
local function fuzz_escaped_text_is_shown(): Fuzz.Target
  return Fuzz.target({
    name = "html tree of escaped text",
    gen = function(src: Fuzz.Source): string
      local parts: mut {string} = {}
      while Fuzz.more(src, #parts, 20) do parts[#parts + 1] = Fuzz.pick(src, PIECES) end
      return (table.concat(parts):gsub("[\r%z\n]", ""))
    end,
    check = function(input: string): boolean, string
      local page = assert(HtmlTree.read("<pre>" .. Html.raw(Html.escape(input))))
      local shown = HtmlTree.text(page)
      return shown == input, ("shown as %q"):format(shown)
    end,
  })
end

--- A page of 250 KB, read.
local function bench_a_page_of_250_kb(b: Bench.B)
  local page = "<!DOCTYPE html><ul>" .. ("<li class=\"post\" id=\"p12\"><a href=\"/posts/12?a=1&amp;b=2\" title=\"A &quot;title&quot;\">" ..
    "Some words &amp; more</a><p>A paragraph of plain text with <b>bold</b> words, about as long as those of a news page " ..
    "are.</p></li>\n"):rep(1200)
  b.bytes = #page
  for _ = 1, b.n do
    assert(HtmlTree.read(page))
  end
end

--- Its text, once read.
local function bench_the_text_of_that_page(b: Bench.B)
  local page = assert(HtmlTree.read(("<li><a href=x>Some words</a><p>A paragraph of <b>bold</b> words.</p></li>\n"):rep(1200)))
  b.reset()
  for _ = 1, b.n do
    assert(#HtmlTree.text(page) > 1000)
  end
end
