--- [`cosmic.markdown`]: the blocks and inline forms it reads, and that
--- hostile text never becomes script, an attribute or a loaded resource.
local type Bench = require("cosmic.bench")
local Clock = require("cosmic.clock")
local Html = require("cosmic.html")
local Markdown = require("cosmic.markdown")
local String = require("cosmic.string")

local function render(text: string): string
  return Html.raw(Markdown.html(text))
end

local function has(text: string, part: string)
  assert(String.contains(text, part), ("missing %q in %q"):format(part, text))
end

local function lacks(text: string, part: string)
  assert(not String.contains(text, part), ("found %q in %q"):format(part, text))
end

local function test_paragraph_and_inline()
  assert(render("a **b** *c* ***d*** ~~e~~ `f`") ==
      "<p>a <strong>b</strong> <em>c</em> <em><strong>d</strong></em> <del>e</del> <code>f</code></p>\n")
  assert(render("snake_case_word 2*3*4") == "<p>snake_case_word 2<em>3</em>4</p>\n")
  assert(render("one\ntwo  \nthree\\\nfour") == "<p>one\ntwo<br>\nthree<br>\nfour</p>\n")
  assert(render("a \\*b\\* \\<i>") == "<p>a *b* &lt;i&gt;</p>\n")
end

local function test_headings_and_breaks()
  assert(render("# A #\n## B\n###### F\n####### no") == "<h1>A</h1>\n<h2>B</h2>\n<h6>F</h6>\n<p>####### no</p>\n")
  assert(render("Title\n===\n\nSub\n---") == "<h1>Title</h1>\n<h2>Sub</h2>\n")
  assert(render("a\n\n***\n\nb") == "<p>a</p>\n<hr>\n<p>b</p>\n")
end

local function test_code()
  assert(render("```lua\nlocal x = <1>\n```") == "<pre><code class=\"language-lua\">local x = &lt;1&gt;\n</code></pre>\n")
  assert(render("~~~\na\n\nb") == "<pre><code>a\n\nb\n</code></pre>\n")
  assert(render("    x < y\n\n    z") == "<pre><code>x &lt; y\n\nz\n</code></pre>\n")
  assert(render("`` a`b ``") == "<p><code>a`b</code></p>\n")
  assert(render("``` \n```") == "<pre><code></code></pre>\n")
end

local function test_lists_and_quotes()
  assert(render("- a\n- b\n  - c") == "<ul>\n<li>a</li>\n<li>b\n<ul>\n<li>c</li>\n</ul></li>\n</ul>\n")
  assert(render("3. a\n4. b") == "<ol start=\"3\">\n<li>a</li>\n<li>b</li>\n</ol>\n")
  assert(render("- a\n\n- b") == "<ul>\n<li><p>a</p></li>\n<li><p>b</p></li>\n</ul>\n")
  assert(render("> a\n> b\n>\n> - c") == "<blockquote>\n<p>a\nb</p>\n<ul>\n<li>c</li>\n</ul>\n</blockquote>\n")
  assert(render("para\n- item") == "<p>para</p>\n<ul>\n<li>item</li>\n</ul>\n")
end

local function test_table()
  local html = render("| a | b |\n|:--|--:|\n| 1 | `x\\|y` |\n| 2 |")
  has(html, '<th align="left">a</th>')
  has(html, '<th align="right">b</th>')
  has(html, "<td align=\"right\"><code>x|y</code></td>")
  has(html, '<td align="right"></td>')
  has(render("a | b\n--- | ---\nc | d"), "<td>c</td>")
  assert(render("a\n---") == "<h2>a</h2>\n")
end

local function test_links()
  assert(render("[a](https://x.com/p?a=1&b=2 \"t\")") ==
      '<p><a href="https://x.com/p?a=1&amp;b=2" title="t" rel="noopener noreferrer">a</a></p>\n')
  assert(render("<https://x.com>") == '<p><a href="https://x.com" rel="noopener noreferrer">https://x.com</a></p>\n')
  assert(render("[a [b]](/p)") == '<p><a href="/p" rel="noopener noreferrer">a [b]</a></p>\n')
  assert(render("[open](") == "<p>[open](</p>\n")
  assert(render("[x]") == "<p>[x]</p>\n")
  assert(render("[![img](a.png)](/p)") == '<p><a href="/p" rel="noopener noreferrer">img</a></p>\n')
end

local function test_inline_alone()
  assert(Html.raw(Markdown.inline("# a *b*")) == "# a <em>b</em>")
end

local function test_raw_html_is_text()
  local html = render("<script>alert(1)</script>\n\n<img src=x onerror=alert(1)>\n\n&lt;b&gt; <b>x</b>")
  lacks(html, "<script")
  lacks(html, "<img")
  lacks(html, "<b>")
  has(html, "&lt;script&gt;")
  has(html, "&amp;lt;b&amp;gt;")
end

local function test_a_folded_part()
  assert(render("<details>\n<summary>a &lt;b&gt; &amp;lt; *c* &copy;</summary>\n\n```\n</details>\n```\n\n</details>\nafter") ==
      "<details>\n<summary>a &lt;b&gt; &amp;lt; *c* &amp;copy;</summary>\n<pre><code>&lt;/details&gt;\n</code></pre>\n</details>\n<p>after</p>\n")
  assert(render("a\n<details open><summary>b</summary>\nc\n</details>") ==
      "<p>a</p>\n<details open>\n<summary>b</summary>\n<p>c</p>\n</details>\n")
  assert(render("<details>\n<details>\n\n</details>\n</details>") == "<details>\n<details>\n</details>\n</details>\n")
  -- A fence in a list's item ends with it, and what it holds closes nothing.
  has(render("- ```\n  x\n  ```\n\n<details>\nb\n</details>"), "</ul>\n<details>\n<p>b</p>\n</details>\n")
  has(render("<details>\n- ```\n  </details>\n  ```\n\n</details>"), "&lt;/details&gt;\n</code></pre></li>\n</ul>\n</details>\n")
  has(render("- a\n  <details>\n  b\n  </details>"), "<details>\n<p>b</p>\n</details></li>")
  has(render("| a |\n|---|\n| b |\n<details>\nc\n</details>"), "</table>\n<details>\n<p>c</p>\n</details>\n")
  -- What does not close, holds more than that word or stands elsewhere is text.
  has(render("<details>\na"), "&lt;details&gt;")
  has(render("a\n</details>"), "&lt;/details&gt;")
  has(render("<details onclick=x>\n</details>"), "&lt;details onclick")
  has(render("<details><b>\n</details>"), "&lt;details&gt;&lt;b&gt;")
  has(render("a <details> b </details>"), "&lt;details&gt;")
  has(render("<details><summary><script>x</script></summary>\n</details>"), "<summary>&lt;script&gt;")
end

local function test_urls_run_nothing()
  for _, url in ipairs({ "javascript:alert(1)", " JaVaScRiPt:alert(1)", "java\tscript:alert(1)", "data:text/html,<script>",
      "vbscript:x", "//evil.example/x", "&#106;avascript:alert(1)" }) do
    local html = render("[x](" .. url:gsub(" ", "%%20") .. ") [y](<" .. url .. ">)")
    lacks(html, 'href="javascript')
    lacks(html, 'href="data:')
    lacks(html, 'href="vbscript')
    lacks(html, 'href="//')
  end
  has(render("[x](javascript:alert(1))"), 'href="about:invalid"')
  has(render("<javascript:alert(1)>"), 'href="about:invalid"')
end

local function test_no_attribute_breaks_out()
  local html = render("[a](http://x \"\\\" onmouseover=\\\"alert(1)\") [b](/p\"q)")
  lacks(html, '" onmouseover=')
  has(html, "&quot; onmouseover=&quot;")
  local fence = render("```\"><script>x</script>\ncode\n```")
  lacks(fence, "<script")
  lacks(fence, "class=")
  lacks(render("```a b\nx\n```"), "b\"")
  has(render("```c++\nx\n```"), 'class="language-c++"')
end

local function test_images_are_never_loaded()
  local html = render("![alt](http://evil.example/p.png?leak=1)")
  lacks(html, "<img")
  lacks(html, "src=")
  has(html, ">alt</a>")
end

local function test_nul_and_odd_bytes()
  assert(render("a\0b") == "<p>a\u{FFFD}b</p>\n")
  assert(render("a\r\nb\rc") == "<p>a\nb\nc</p>\n")
  assert(render("") == "")
  assert(render("\n\n") == "")
  assert(render("\xff\xfe <x>") == "<p>\xff\xfe &lt;x&gt;</p>\n")
end

local function test_deep_nesting_stays_text_and_does_not_overflow()
  local html = render(("> "):rep(2000) .. "x")
  assert(#html > 0)
  has(html, "x")
  local list = {}
  for i = 1, 500 do
    list[#list + 1] = ("  "):rep(i) .. "- x"
  end
  assert(#render(table.concat(list, "\n")) > 0)
end

local SMALL, LARGE, ATTEMPTS = 4000, 64000, 3
local SMALL_RUNS, LARGE_RUNS = 3, 1
local LIMIT = 64
local FLOOR_NS = 100000
local GIVE_UP_NS = 500000000

--- Nanoseconds of CPU time to render `text` repeated up to `size` bytes; the fastest of `runs`. CPU time, not elapsed
--- time, so a loaded runner does not count the stretches in which it ran something else.
local function nanoseconds(text: string, size: integer, runs: integer): integer
  local input = text:rep(size // #text)
  local best = math.maxinteger
  for _ = 1, runs do
    local start = Clock.cpu_ns()
    local _ = render(input)
    best = math.min(best, Clock.cpu_ns() - start)
  end
  return best
end

--- Rendering sixteen times the text takes about sixteen times as long, not 256. `LIMIT` is the middle of the two on a
--- log scale, so a quarter of the work turning quadratic, or four times the cost of the linear work, fails. One slow
--- run (a pause in the collector) can still skew a measurement, so a piece passes on the first of `ATTEMPTS`
--- measurements under the limit; real superlinear work fails every one of them. The small size is the fastest of
--- `SMALL_RUNS` runs and the large size is `LARGE_RUNS` run, so a pass costs under a second on a development machine and
--- a loaded runner stays inside the test's 10 s timeout. Noise on either size only raises the ratio, and the next attempt
--- corrects it. The small size is 4000 bytes, so a quadratic term under about a quarter of the linear cost at that size
--- can pass. `FLOOR_NS` keeps a piece that renders in microseconds from dividing by noise. A large run past `GIVE_UP_NS`
--- whose ratio is past twice the limit ends the attempts, so quadratic work (a ratio near 256) fails with its ratios
--- instead of running into the test's timeout. A slow ratio under that is tried again: on a loaded aarch64 runner a
--- linear piece's large run passed `GIVE_UP_NS` once at 80x, which alone ended its attempts.
local function test_pathological_input_is_linear()
  for _, piece in ipairs({ "[", "[a](", "![", "`", "``", "*a ", "_a ", "**a *b ", "~~a ", "<a ", "> ", "- ", "1. ",
      "| a |\n", "[a](b \"", "\\", "&", "    ", "```\n", "[a](b) ", "*a* ", "[`", "[a `", "![![", "[`x``x```x````x`````x", "<details>\n",
      "<details>\n</details>\n", "</details>\n", "[](a)\\b " }) do
    local seen = {}
    local ok = false
    for _ = 1, ATTEMPTS do
      local small = math.max(nanoseconds(piece, SMALL, SMALL_RUNS), FLOOR_NS)
      local large = nanoseconds(piece, LARGE, LARGE_RUNS)
      seen[#seen + 1] = ("%.1fx"):format(large / small)
      if large < small * LIMIT then
        ok = true
        break
      end
      if large > GIVE_UP_NS and large >= small * LIMIT * 2 then break end
    end
    assert(ok, ("%q: %dx the text took %s as long"):format(piece, LARGE // SMALL, table.concat(seen, ", ")))
  end
  -- Many nested pairs at once: tags are joined once, not rebuilt per pair.
  local n = 60000
  assert(#render(("*"):rep(n) .. "a" .. ("*"):rep(n)) > 0)
end

--- Blanks inside a heading stay, and those before its closing marks go with them.
local function test_a_run_of_blanks_in_a_heading()
  local size = 2000
  local blanks = (" "):rep(size)
  for text, want in pairs({
      ["# a" .. blanks .. "b"] = "<h1>a" .. blanks .. "b</h1>\n",
      ["# a" .. blanks .. "#"] = "<h1>a</h1>\n",
      ["# a" .. blanks .. "#b"] = "<h1>a" .. blanks .. "#b</h1>\n",
  }) do
    assert(render(text) == want)
  end
end

local function test_a_headings_closing_marks()
  assert(render("# a ##") == "<h1>a</h1>\n")
  assert(render("# a\t#") == "<h1>a</h1>\n")
  assert(render("# a#") == "<h1>a#</h1>\n")
  assert(render("# a # b") == "<h1>a # b</h1>\n")
  assert(render("# ##") == "<h1></h1>\n")
  assert(render("#") == "<h1></h1>\n")
end

--- Rows shorter than their header get empty cells up to a count held for the whole document, nested tables included,
--- and then stay short: n columns over n short rows would make n * n cells.
local function test_padding_of_short_rows_is_bounded()
  local function cells(text: string): integer
    local _, count = render(text):gsub("<td>", "")
    return count
  end
  local function short(columns: integer, rows: integer, prefix: string): string
    return prefix .. ("|a"):rep(columns) .. "\n" .. prefix .. ("|-"):rep(columns) .. "\n" .. (prefix .. "a\n"):rep(rows)
  end
  assert(cells(short(20, 100, "")) == 2000, "an ordinary table is filled in")
  assert(cells(short(400, 400, "")) == 400 + 20000)
  assert(cells(short(400, 400, "") .. "\n" .. short(400, 400, "> ")) == 800 + 20000, "one count for a document")
  has(render(short(400, 400, "")), "<tr>\n<td>a</td>\n</tr>\n</tbody>")
end

--- The CommonMark forms the dialect once read otherwise: emphasis that
--- closes out of order, a code span that holds the `]` of a link's text,
--- a tab after a list marker, and an image in a link's text.
local function test_commonmark_gaps()
  assert(render("*a **b* c**") == "<p><em>a <em><em>b</em> c</em></em></p>\n")
  assert(render("**a *b** c*") == "<p><em><em>a <em>b</em></em> c</em></p>\n")
  assert(render("[a `b](c)` d") == "<p>[a <code>b](c)</code> d</p>\n")
  assert(render("[`a`](b)") == '<p><a href="b" rel="noopener noreferrer"><code>a</code></a></p>\n')
  assert(render("[a ``b](c) d") == '<p><a href="c" rel="noopener noreferrer">a ``b</a> d</p>\n')
  assert(render("-\tfoo") == "<ul>\n<li>foo</li>\n</ul>\n")
  assert(render("1.\tfoo\n\n\tbar") == "<ol>\n<li><p>foo</p>\n<p>bar</p></li>\n</ol>\n")
  assert(render("[a ![b](c) d](e)") == '<p><a href="e" rel="noopener noreferrer">a b d</a></p>\n')
  assert(render("![a ![b](c) d](e)") == '<p><a href="e" rel="noopener noreferrer">a b d</a></p>\n')
  assert(render("[a \\`b](c)`") == '<p><a href="c" rel="noopener noreferrer">a `b</a>`</p>\n')
  -- A span closing past what is read of a label gives up the link.
  has(render("[a `b](u) " .. ("x"):rep(2100) .. "`"), "<p>[a <code>b](u) xxx")
  -- Images nested in a link's text past 16 deep stay text, so each level is read once.
  local deep = ("!["):rep(40) .. "x" .. ("](u)"):rep(40)
  has(render("[" .. deep .. "](v)"), "![x](u)")
end

local function test_line_breaks_and_a_nul_are_read_alike_wherever_they_stand()
  local want = "<p>a <em>b</em>\nc</p>\n<p>d</p>\n"
  for _, ending in ipairs({ "\n", "\r\n", "\r" }) do
    assert(render((("a *b*\nc\n\nd"):gsub("\n", ending))) == want)
  end
  assert(render("a\0b") == "<p>a\u{FFFD}b</p>\n")
  assert(Html.raw(Markdown.inline("a\r\nb\0")) == "a\nb\u{FFFD}")
end

local function test_a_list_is_loose_by_a_blank_line_between_blocks_of_an_item_alone()
  assert(render("- a\n  - b\n\n    c\n- d") ==
      "<ul>\n<li>a\n<ul>\n<li><p>b</p>\n<p>c</p></li>\n</ul></li>\n<li>d</li>\n</ul>\n")
  has(render("- a\n  - b\n\n  c"), "<li><p>a</p>")
  has(render("- a\n  - b\n\n- c"), "<li><p>a</p>")
end

local function test_a_tab_after_a_quotes_mark_is_counted_from_the_lines_start()
  assert(render(">\t\tfoo") == "<blockquote>\n<pre><code>  foo\n</code></pre>\n</blockquote>\n")
  assert(render("> >\t  foo") == "<blockquote>\n<blockquote>\n<p>foo</p>\n</blockquote>\n</blockquote>\n")
  assert(render("> - a\n> \t- b") == render("> - a\n>   - b"))
  has(render("> \t\tfoo"), "<code>  foo\n")
end

local function test_an_image_has_the_words_in_its_brackets()
  local kids = Markdown.read("![a *b* `c`](d.png) ![](e.png) [f](g.md)").blocks[1]!.node.kids
  assert(kids[1]!.alt == "a b c")
  assert(kids[3]!.alt == "" and kids[3]!.kids[1]!.text == "e.png")
  assert(kids[5]!.kind == "link" and kids[5]!.alt == nil)
end

local function test_an_autolink_in_a_link_is_its_text()
  assert(render("[a <https://x.com> b](/y)") ==
      '<p><a href="/y" rel="noopener noreferrer">a https://x.com b</a></p>\n')
end

local function test_a_block_that_the_text_leaves_open_ends_with_its_last_line()
  assert(render("```\na\n") == "<pre><code>a\n</code></pre>\n")
  assert(render("```\na\n\n") == "<pre><code>a\n\n</code></pre>\n")
end

local function test_a_time_with_its_zone()
  local function time(text: string): string
    return '<time datetime="' .. text .. '">' .. text .. "</time>"
  end
  local a, b = "2026-12-25T18:11:05-08:00", "2026-12-26T02:11:05.25Z"
  assert(render("*" .. a .. "*, <" .. b .. ".\n" .. a) == "<p><em>" .. time(a) .. "</em>, &lt;" .. time(b) .. ".\n" .. time(a) .. "</p>\n")
  assert(render("_" .. a .. "_ ~~" .. a .. "~~") == "<p><em>" .. time(a) .. "</em> <del>" .. time(a) .. "</del></p>\n")
  assert(render("at:" .. a .. ": (" .. b .. ")") == "<p>at:" .. time(a) .. ": (" .. time(b) .. ")</p>\n")
  assert(render("[" .. a .. "](/x) `" .. a .. "`"):find("<time", 1, true) == nil)
  for _, other in ipairs({ "2026-12-25T18:11:05", "2026-12-25", "x" .. a, a .. "0", "2026-12-25T18:11:05Zed", "2026-12-25T18:11Z",
      "/log/" .. a .. ".txt", a .. ".txt", "/x?t=" .. a, a .. "-x", a .. ":80", "log_" .. a .. "_x", a .. "_x", "a_" .. b }) do
    assert(render(other) == "<p>" .. other .. "</p>\n", other)
  end
end

local function test_list_from_zero()
  assert(render("0. a\n1. b") == '<ol start="0">\n<li>a</li>\n<li>b</li>\n</ol>\n')
end

--- The runs of text in `text` that is one block: each as what shows, and what of the source it stands for.
local function runs(text: string): string
  local out: mut {string} = {}
  local function walk(node: Markdown.Node, offset: integer)
    if node.kind == "text" then
      local from = offset + node.offset - 1
      table.insert(out, ("[%s=%s]"):format(node.text or "", text:sub(from, from + node.length - 1)))
    end
    for _, kid in ipairs(node.kids) do
      walk(kid, offset)
    end
  end
  for _, block in ipairs(Markdown.read(text).blocks) do
    walk(block.node, block.offset)
  end
  return table.concat(out)
end

local function test_a_run_of_text_says_its_bytes_in_the_source()
  assert(runs("a **b** \\*c") == "[a =a ][b=b][ = ][*c=*c]")
  assert(runs("a_b_c ~d") == "[a_b_c ~d=a_b_c ~d]", "text with no mark in it is one run")
  assert(runs("> one\n> two") == "[one\n=one\n][two=two]")
  assert(runs("one\r\ntwo") == "[one=one][\n=\r\n][two=two]")
  assert(runs("- a\n  ```lua\n  x\n   y\n  ```") == "[a=a][x\n=x\n][ y\n= y\n]")
  assert(runs("```\nx\ny\n```") == "[x\ny\n=x\ny\n]")
  assert(runs("\t\tx\ty") == "[    =\t\t][x\ty=x\ty][\n=]")
  assert(runs("| a\\|b |\n|--|\n| `c` |") == "[a=a][|b=|b][c=c]")
  assert(runs("<details><summary>a &lt;b</summary>\n\nc\n</details>") == "[a =a ][<=&lt;][b=b][c=c]")
  assert(runs("[](a\\*b) [x](y) <http://z>") == "[a=a][*b=*b][ = ][x=x][ = ][http://z=http://z]")
  assert(runs("a\0b") == "[a=a][\u{FFFD}=\0][b=b]")
  assert(runs("`a\nb`") == "[a b=a\nb]")
end

local function test_a_node_says_what_it_is()
  local blocks = Markdown.read("# T\n\n```form task\nname: words\n```\n\n3. a\n").blocks
  assert(#blocks == 3)
  local title, form, list = blocks[1]!, blocks[2]!, blocks[3]!
  assert(title.node.kind == "heading" and title.node.level == 1)
  assert(form.offset == 6 and form.node.language == "form" and form.node.info == "form task")
  assert(form.node.text == "name: words\n" and form.node.length == #"```form task\nname: words\n```")
  assert(list.node.start == 3 and list.node.kids[1]!.kids[1]!.tight == true)
end

--- What `draw` does not write is as usual, down to what is in it.
local function test_a_function_writes_a_node_in_its_own_way()
  local function draw(node: Markdown.Node): {Markdown.Piece}?
    if node.kind == "text" then
      return { { html = Html.escape("<" .. tostring(node.offset) .. ">"), node = node } }
    end
    if node.language == "chart" then
      return { { html = Html.escape("chart " .. (node.text or "")) } }
    end
    if node.kind ~= "link" then return nil end
    return { { html = Html.escape("(") }, { node = node }, { node = node.kids[1] }, { html = Html.escape(")") } }
  end
  local function drawn(text: string): string
    local out: mut {string} = {}
    for _, block in ipairs(Markdown.read(text).blocks) do
      out[#out + 1] = Html.raw(Markdown.write(block.node, draw))
    end
    return table.concat(out)
  end
  assert(drawn("- *a* [b](/c)") ==
      '<ul>\n<li><em>&lt;4&gt;</em>&lt;6&gt;(<a href="/c" rel="noopener noreferrer">&lt;8&gt;</a>b)</li>\n</ul>\n')
  assert(drawn("```chart\n1 2\n```") == "chart 1 2\n")
end

--- The numbers of the blocks of `after` whose node is one of `before`.
local function same_nodes(before: Markdown.Document, after: Markdown.Document): string
  local old: mut {Markdown.Node: boolean} = {}
  for _, block in ipairs(before.blocks) do
    old[block.node] = true
  end
  local out: mut {string} = {}
  for i, block in ipairs(after.blocks) do
    if old[block.node] ~= nil then out[#out + 1] = tostring(i) end
  end
  return table.concat(out, " ")
end

local function test_a_block_that_did_not_change_keeps_its_node()
  local function kept(old: string, new: string): string
    local before = Markdown.read(old)
    return same_nodes(before, Markdown.read(new, before))
  end
  assert(kept("a\n\nb\n\nc", "a\n\nb\n\nc d") == "1 2")
  assert(kept("a\n\nb\n", "a\n\nb\n\nc") == "1 2")
  assert(kept("a\n\nb\n\nc\n\nd", "a\n\nlong b\n\nc\n\nd") == "1 3 4", "what stands after a change only moved")
  assert(kept("a\n\n<details>\n\nb\n\nc\n", "a\n\n<details>\n\nb\n\nc\n</details>\n") == "1", "an end that comes late folds what is there")
  assert(kept("a\n\n```\nb", "a\n\n```\nb\n```\nc") == "1")
end

local function test_a_change_ahead_of_the_first_block_is_read()
  for _, new in ipairs({ "NEW\n\na\n\nb\n\nc\n", "h\n\n\nb\n\nc\n\nd\n", "    x\na\n\nb\n\nc\n" }) do
    local out: mut {string} = {}
    for _, block in ipairs(Markdown.read(new, Markdown.read("\n\na\n\nb\n\nc\n")).blocks) do
      out[#out + 1] = Html.raw(Markdown.write(block.node))
    end
    assert(table.concat(out) == render(new), new)
  end
end

--- The empty cells that the tables ahead of one leave to it are part of how it is read.
local function test_a_table_with_other_empty_cells_is_not_the_same()
  local wide = ("|a"):rep(101) .. "|\n" .. ("|-"):rep(101) .. "|\n" .. ("|x|\n"):rep(200)
  local tail = "\n|a|b|\n|-|-|\n|x|\n"
  local function cells(text: string, before: string): integer
    local blocks = Markdown.read(text, Markdown.read(before)).blocks
    return #blocks[#blocks]!.node.kids[2]!.kids
  end
  assert(cells("y\n" .. tail, wide .. tail) == 2)
  assert(cells(wide .. tail, "y\n" .. tail) == 1)
  -- The table that is the first one as before uses up all that is left, with and without the change.
  local function row(n: integer): string
    return "\n" .. ("|a"):rep(n) .. "|\n" .. ("|-"):rep(n) .. "|\n|x|\n"
  end
  local most = ("|a"):rep(101) .. "|\n" .. ("|-"):rep(101) .. "|\n" .. ("|x|\n"):rep(199)
  local before = Markdown.read(most .. row(41) .. row(101) .. "\nend\n\nend\n")
  local after = Markdown.read(most .. "\nx\n" .. row(101) .. "\nend\n\nend\n", before)
  assert(#after.blocks[3]!.node.kids[2]!.kids == 101)
end

local function test_emphasis_past_16_deep_shows_nothing()
  local marks = ("*"):rep(40)
  assert(render(marks .. "a" .. marks) == "<p>" .. ("<strong>"):rep(16) .. "a" .. ("</strong>"):rep(16) .. "</p>\n")
end

--- The work for a line at the end does not grow with the text ahead of it, but for a copy of the list of its blocks.
local function test_a_line_at_the_end_of_a_long_text_is_cheap()
  local text = ("A line with `code` and *more*, and [a link](/x).\n\n"):rep(20000)
  local before = Markdown.read(text)
  local whole = Clock.now_ns()
  local _ = Markdown.read(text .. "x")
  whole = Clock.now_ns() - whole
  local best = whole
  for _ = 1, 5 do
    local began = Clock.now_ns()
    local _ = Markdown.read(text .. "x", before)
    best = math.min(best, Clock.now_ns() - began)
  end
  assert(best * 10 < whole, ("read on in %d ns, whole in %d ns"):format(best, whole))
end

--- A page of prose as the guides are written: short runs of text between code spans, links and emphasis.
local BENCH_PAGE <const> = string.rep("## A heading\n\nA line of prose with `code`, a [link](/a?b=c&d) and *some* " ..
    "emphasis, that\ngoes on to a second line, isn't **long**, and ends.\n\n- an item\n- another, with `more`\n\n", 100)

local function bench_html_prose_17_kb(b: Bench.B)
  b.bytes = #BENCH_PAGE
  for _ = 1, b.n do
    local _ = Markdown.html(BENCH_PAGE)
  end
end

local function bench_html_prose_170_kb(b: Bench.B)
  local text = BENCH_PAGE:rep(10)
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Markdown.html(text)
  end
end

local function bench_read_a_line_more_of_170_kb(b: Bench.B)
  local text = BENCH_PAGE:rep(10)
  local before = Markdown.read(text)
  local more = text .. "- a line\n"
  b.reset()
  for _ = 1, b.n do
    local _ = Markdown.read(more, before)
  end
end

local function bench_read_a_letter_more_in_the_middle_of_170_kb(b: Bench.B)
  local text = BENCH_PAGE:rep(10)
  local before = Markdown.read(text)
  local at = assert(text:find("on to a", #text // 2, true))
  local more = text:sub(1, at) .. "x" .. text:sub(at + 1)
  b.reset()
  for _ = 1, b.n do
    local _ = Markdown.read(more, before)
  end
end
