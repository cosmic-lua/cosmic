--- What [`cosmic.html.markdown`] writes of a page, and that its words cannot become Markdown of their own.
local Bench = require("cosmic.bench")
local Fuzz = require("cosmic.fuzz")
local Html = require("cosmic.html")
local HtmlMarkdown = require("cosmic.html.markdown")
local HtmlTree = require("cosmic.html.tree")
local Markdown = require("cosmic.markdown")

local function written(page: string, base?: string): string
  return HtmlMarkdown.write(assert(HtmlTree.read(page)), { base = base })
end

--- Each case is a page and its Markdown.
local function check(cases: {{string}})
  for _, case in ipairs(cases) do
    local got = written(case[1]!)
    assert(got == case[2], ("%q\nis %q\nnot %q"):format(case[1], got, case[2]))
  end
end

local function test_blocks()
  check({
    { "", "" }, { " \n ", "" },
    { "<h1>Tea</h1><h2>a<br>b</h2><p>One\n two<p>Three", "# Tea\n\n## a b\n\nOne two\n\nThree" },
    { "<h3></h3>x<hr>y", "x\n\n___\n\ny" },
    { "a<br>b<br><br>c<br>", "a\\\nb\n\nc" },
    { "<blockquote>a<p>b<blockquote>c</blockquote></blockquote>d", "> a\n>\n> b\n>\n> > c\n\nd" },
    { "<dl><dt>t<dd>d</dl>", "t\n\nd" },
    { "<title>t</title><script>s</script><p hidden>h</p><!-- c -->v", "v" },
    { "a&nbsp;&nbsp;b\u{2003}c&#x2028;d\u{85}e", "a b c d e" },
    { "<pre>a\n  b ```\n</pre>", "````\na\n  b ```\n````" },
    { "<pre><code class='x language-lua'>x = 1</code></pre>", "```lua\nx = 1\n```" },
    { "<pre>  \n</pre>", "" },
    { "<pre class='language-a`b'>x<br>y<table><tr><td>1<td>2</table><script>s</script></pre>", "```\nx\ny\n1\t2\n```" },
    { "<h1>a #</h1><h2>C#</h2>", "# a \\#\n\n## C\\#" },
    { "a<svg><p>b</svg>", "a\n\nb" },
  })
end

local function test_emphasis_is_left_out_where_it_would_not_be_read_back()
  check({
    { "a <b> b </b> c <i>d</i><s>e</s> <del>f</del>", "a **b** c *d*e ~~f~~" },
    { "<b>a <i>b</i></b><i>c</i>", "**a *b***c" },
    { "x<b>y</b>z <b>.</b>a <em>.x</em>b", "x**y**z .a *.x*b" },
    { "<b>a<p>b</b>c", "**a**\n\n**b**c" },
    { "<code>a`b</code> <code>``</code> <code> x </code> <b><code>c</code></b>", "``a`b`` ``` `` ``` `x` **`c`**" },
    { "<b>a<i>.b</i></b>", "**a.b**" },
    -- Readers differ on whether an Arabic comma is punctuation; none takes a letter for it.
    { "<b>x\u{60C}</b>y <b>\u{6211}</b>\u{4F60}", "x\u{60C}y **\u{6211}**\u{4F60}" },
    { "<b>x.</b>&#1;y <b>x.</b>, y", "x.\1y **x.**, y" },
    { "<b><i>a</i>x <i><s>.b</s></i></b>", "***a*x .b**" },
  })
end

local function test_words_are_not_markup()
  check({
    { "*a* _b_ a_b `c` [d](e) ![f](g) \\ ~~h~~ a|b 2 < 3",
      "\\*a\\* \\_b\\_ a_b \\`c\\` \\[d\\](e) !\\[f\\](g) \\\\ \\~\\~h\\~\\~ a|b 2 < 3" },
    { "&lt;b>x&lt;/b> &amp;amp; & b &amp;#35;", "\\<b>x\\</b> \\&amp; & b \\&#35;" },
    { "&lt;1@evil.com> &lt;", "\\<1@evil.com> \\<" },
    -- A reader may drop a byte order mark, and see what is behind it.
    { "&#xFEFF;# a<p>b&#xFEFF;c", "\\# a\n\nbc" },
    { "1. a<p># b<p>- c<p>+ d<p>> e<p>1) f", "1\\. a\n\n\\# b\n\n\\- c\n\n\\+ d\n\n\\> e\n\n1\\) f" },
    { "---<p>===<p>:-- | --:<p>[a]: http://x.y", "\\---\n\n\\===\n\n\\:-- | --:\n\n\\[a\\]: http://x.y" },
    { "<p>a<br># b<br>- c<p>&nbsp;- d", "a\\\n\\# b\\\n\\- c\n\n\\- d" },
  })
  -- Two code spans that touch would end each other, and what the second holds would be markup.
  local touching = "<code>a</code><b><code>`[b](javascript:c) &lt;script></code></b>d"
  check({ { touching, "`a`\\`\\[b\\](javascript:c) \\<script>d" } })
  -- Code whose end would make the link's words the name of a reference.
  local tricky = written('<a href="/u"><code>]::</code></a>')
  assert(tricky:find("`", 1, true) == nil and Html.raw(Markdown.html(tricky)):find("]::</a>", 1, true) ~= nil, tricky)
end

local function test_links_and_images()
  check({
    { '<a href="/u?a=(1">x</a> <a href="u v">y</a> <a href="//h/p">p</a> <a href="mailto:a@b.c">m</a>',
      "[x](/u?a=%281) [y](u%20v) [p](//h/p) [m](mailto:a@b.c)" },
    { '<a href=")(">a</a> <a href="(((((((((x)))))))))">b</a> <a href="?a&amp;copy;=<b>`\\">c</a>',
      "[a](%29%28) [b](" .. ("%28"):rep(9) .. "x" .. ("%29"):rep(9) .. ") [c](?a\\&copy;=%3Cb%3E%60%5C)" },
    { "<a href='&nbsp;javascript:a'>a</a> <a href='&#xFEFF;javascript:a'>b</a> <a href='&#1;java\tscript:a'>c</a>",
      "[a](%C2%A0javascript:a) [b](%EF%BB%BFjavascript:a) c" },
    { '<a>a</a> <a href="">b</a> <a href="#n">c</a> <a href="data:x">d</a>', "a b c d" },
    { '<a href=" java\nscript:alert(1)">a</a> <a href="JAVASCRIPT:x">b</a> <a href="java&#1;script:x">c</a>',
      "a b [c](java%01script:x)" },
    -- On the first block that has words.
    { "<a href=/x><h2>T</h2><p>words</p></a>", "## [T](/x)\n\nwords" },
    { '<a href="/a"><img src=i.png alt="A [b]"></a> <img src="data:x" alt=no> <img src=y>', "[![A \\[b\\]](i.png)](/a) no" },
    { ("<a href='/%s'>long</a>"):format(("x"):rep(2001)), "long" },
  })
end

local function test_a_base_makes_relative_links_whole()
  local page = "<a href=b>x</a> <a href=/c?d>y</a> <img src=../i.png alt=z>"
  assert(written(page, "https://e.com/p/q/a") ==
      "[x](https://e.com/p/q/b) [y](https://e.com/c?d) ![z](https://e.com/p/i.png)", written(page, "https://e.com/p/q/a"))
  assert(written("<base href=/r/>" .. page, "https://e.com/p") ==
      "[x](https://e.com/r/b) [y](https://e.com/c?d) ![z](https://e.com/i.png)")
  assert(written("<base href=http://f.org/s/><a href=b>x</a>") == "[x](http://f.org/s/b)")
  assert(written("<base href=javascript:x><a href=b>x</a>", "https://e.com/") == "[x](https://e.com/b)")
  -- The first with a URL counts, and a base of another kind makes no links.
  assert(written("<base target=t><base href=http://f.org/><base href=http://g.org/><a href=b>x</a>") == "[x](http://f.org/b)")
  assert(written("<base href='http://e.com/a&amp;copy;/'><a href=b>x</a>") == "[x](http://e.com/a\\&copy;/b)")
  assert(written("<svg><base href=http://f.org/></svg><a href=b>x</a>") == "[x](b)")
  assert(written("<base href=/r/><a href=b>x</a>") == "[x](b)")
  assert(written("<a href=b>x</a>", "file:///home/x") == "x")
end

local function test_lists()
  check({
    { "<ul><li>a<li>b<ul><li>c</ul><li>d</ul><ul><li>e</ul>", "- a\n- b\n  - c\n- d\n\n* e" },
    { "<ol start=9><li>a<li>b<p>c</ol><ol><li>e</ol>", "9. a\n10. b\n\n    c\n\n1) e" },
    { "<ul><li><li>x</ul>", "- x" },
    { "<ul><li>a</ul><ul><li></ul><ul><li>b</ul>", "- a\n\n* b" },
    { "<ul><li>a<ol start=3><li>b</ol></ul>", "- a\n\n  3. b" },
    { "<ol start=1234567890><li>a<li value=999999999>b<li>c</ol>", "1. a\n999999999. b\n0. c" },
    -- Directly in a list, not in an item of it.
    { "<ul><li>a<ul></ul></li><ul><li>b</ul></ul>", "- a\n  - b" },
    { "<ul><li><pre>a\n b</pre><li><blockquote>q</blockquote></ul>", "- ```\n  a\n   b\n  ```\n- > q" },
  })
end

local function test_tables()
  check({
    { "<table><tr><th>A<th>B|<tr><td>1<td>2<br>3</table>", "| A | B\\| |\n| --- | --- |\n| 1 | 2 3 |" },
    { "<table><tr><td>a<td>b<tr><td>c</table>", "| | |\n| --- | --- |\n| a | b |\n| c | |" },
    { "<table><tr><th colspan=2>h<th>i<tr><td rowspan=2>1<td>2<td>3<tr><td>4<td>5</table>",
      "| h | | i |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n| | 4 | 5 |" },
    { "<table><caption>Cap</caption><tr><th>a<th>b<tr><td>c<td>d</table>", "Cap\n\n| a | b |\n| --- | --- |\n| c | d |" },
    -- There for layout.
    { "<table><tr><td><h2>x</h2><td>y<tr><td>1<td>2</table>", "## x\n\ny\n\n1 2" },
    { "<table><tr><td><p>x<p>y<td>z<tr><td>1<td>2</table>", "x\n\ny\n\nz\n\n1 2" },
    { "<table><caption><table><tr><td>x</table></caption><tr><td>a<td>b<tr><td>1<td>2</table>", "x\n\na b\n\n1 2" },
    { "<table><tr><th>a<th>b<tr><td><code>c|d</code><td><code>e\\|f</code></table>",
      "| a | b |\n| --- | --- |\n| `c\\|d` | e\\\\\\|f |" },
    { "<table role=presentation><tr><td>a<td>b<tr><td>c<td>d</table>", "a b\n\nc d" },
    { "<table><tr><th>r<td>v</table>", "r v" },
  })
end

local function test_a_node_is_written_alone()
  local page = assert(HtmlTree.read("<nav>menu</nav><main hidden><h1>T</h1>a <b>b</b></main>"))
  assert(HtmlMarkdown.write(HtmlTree.elements(page, "main")[1]!) == "# T\n\na **b**")
  assert(HtmlMarkdown.write(HtmlTree.elements(page, "b")[1]!) == "**b**")
end

--- Small pages whose Markdown would be very large, or very deep.
local function test_limits()
  local deep = written(("<blockquote>"):rep(20000) .. "a<p>b")
  assert(deep == ("> "):rep(10) .. "a\n" .. ("> "):rep(9) .. ">\n" .. ("> "):rep(10) .. "b", deep:sub(1, 200))
  assert(#written(("<ul><li>"):rep(20000) .. "a") < 1000)
  local wide = ("<table><tr><th>a<th>b<tr><td>c<td colspan=1000>d</table>"):rep(200)
  assert(#written(wide) < 400000)
  -- A table that is for layout has used its share of the page's empty cells, so the next has too few.
  local next_table = "<table><tr><th>a<th>b<tr><td>c<td colspan=40>d</table>"
  assert(written(next_table):find("| a | b |", 1, true) == 1)
  assert(written("<table><tr>" .. ("<td colspan=1000>"):rep(20) .. "</table>" .. next_table) == "a b\n\nc d")
  assert(#written(("<table><th><th><caption>"):rep(35000) .. "x") > 0)
  local long = "<base href='http://e.com/" .. ("x"):rep(1900) .. "/'>" .. ("<a href=b>c</a> "):rep(6000)
  local text = written(long)
  assert(#text < 10200000 and text:sub(-2) == " c", #text)
  assert(#written((long:gsub("<a href=b>c</a>", "<img src=b alt=c>"))) < 10200000)
end

--- A link that the page makes again in each paragraph, of a URL too long to write, is resolved only as often as the limit
--- on URLs allows: the last link after those is its words alone.
local function test_the_urls_a_page_reads_are_bounded()
  local function last_link(paragraphs: integer): string?
    local page = "<p><a href='" .. ("a/"):rep(1900) .. "'>" .. ("<p>b"):rep(paragraphs) .. "</a>" ..
      ("<p><a href=/c>d</a>"):rep(200)
    return written(page, "http://e.com/"):match("[^\n]*$")
  end
  assert(last_link(2700) == "d", last_link(2700))
  assert(last_link(10) == "[d](http://e.com/c)", last_link(10))
end

local PIECES: {string} = { "a", "b c", " ", "\n", "1. ", "12) z", "- a", "+", "*", "**", "* x", "_", "__a__", "#", "## ", "`",
  "```", "~~~", "&lt;1@e.com>", "&#xFEFF;", "<code>`[x](http://evil)</code>", "~~", "[x](http://evil)", "[", "](u)", "]", "![", "&lt;b>", "&lt;", "&amp;amp;", "&amp;", "copy;", "|", "|-|",
  "---", "===", "> q", ":", "\\", "&lt;http://evil>", "\u{E9}", "\u{201C}", "\u{6211}", "\u{3002}", "&nbsp;", ".", "(", ")",
  "\t", "[a]: /u", "- [ ] t", "</p>", "<p>", "<ul>", "<ol>", "<li>", "<b>", "</b>", "<i>", "</i>", "<s>", "</s>", "<code>",
  "</code>", '<a href="/u">', '<a href="x y|z*_(">', '<a href="javascript:x">', "</a>", "<h1>", "</h1>", "<blockquote>",
  "</blockquote>", "<pre>", "</pre>", "<table>", "</table>", "<tr>", "<td>", "<th>", "<td colspan=2>", "<br>", "<hr>",
  "<ol start=5>", "<textarea>", "</textarea>", "<div>", "</div>", "</ul>", "</li>" }

--- Any page's Markdown, read by [`cosmic.markdown`], has the words that the page shows, no more links than the page, and
--- none that the page does not have.
local function fuzz_a_page_reads_back(): Fuzz.Target
  return Fuzz.target({
    name = "html markdown",
    gen = function(src: Fuzz.Source): string
      local parts: mut {string} = {}
      while Fuzz.more(src, #parts, 30) do parts[#parts + 1] = Fuzz.pick(src, PIECES) end
      return table.concat(parts)
    end,
    check = function(input: string): boolean, string
      local page = assert(HtmlTree.read(input))
      local text = HtmlMarkdown.write(page)
      local again = assert(HtmlTree.read(Html.raw(Markdown.html(text))))
      local function words(of: HtmlTree.Document): string
        return (HtmlTree.text(of):gsub("\u{FEFF}", ""):gsub("\u{A0}", ""):gsub("%s+", ""))
      end
      if words(page) ~= words(again) then
        return false, ("%q shows %q, not %q"):format(text, words(again), words(page))
      end
      local links = HtmlTree.elements(again, "a")
      if #links > #HtmlTree.elements(page, "a") then
        return false, ("%q has a link of its own"):format(text)
      end
      for _, link in ipairs(links) do
        local href = link.attributes["href"]
        if href ~= "/u" and href ~= "x%20y%7Cz*_%28" then
          return false, ("%q links to %q"):format(text, tostring(href))
        end
      end
      return true, ""
    end,
  })
end

--- A page of 250 KB, once read.
local function bench_the_markdown_of_a_page(b: Bench.B)
  local page = assert(HtmlTree.read("<ul>" .. ("<li><a href=\"/posts/12?a=1&amp;b=2\">Some words &amp; more</a><p>A paragraph " ..
    "of plain text with <b>bold</b> words, about as long as those of a news page are.</p></li>\n"):rep(1700)))
  b.reset()
  for _ = 1, b.n do
    assert(#HtmlMarkdown.write(page) > 1000)
  end
end
