--- Holds [`cosmic.html.patch`] to what its script does in a page, on a tree here. core/wasm/page_check.mjs holds the
--- script itself to a browser's own reading of the same HTML.

local Html = require("cosmic.html")
local HtmlPatch = require("cosmic.html.patch")
local HtmlTree = require("cosmic.html.tree")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")
local Test = require("cosmic.test")

Test.policy{}

local type Node = HtmlTree.Node
local type Element = HtmlTree.Element

--- `pieces` as safe HTML.
local function trusted(pieces: {string}): {Html.SafeHtml}
  local out: mut {Html.SafeHtml} = {}
  for i, piece in ipairs(pieces) do
    out[i] = Html.trust(piece)
  end
  return out
end

--- The changes from `was` to `now` as JSON.
local function said(was: {string}, now: {string}): string
  return assert(Json.encode_any(HtmlPatch.changes(trusted(was), trusted(now))))
end

local function read(html: string, inside: string): mut {Node}
  return assert(HtmlTree.read(html, { inside = inside })).children
end

--- `text` with a character for each UTF-16 unit, so that a unit is a place in it. The second of two is "".
local function wide(text: string): {string}
  local out: mut {string} = {}
  for one in text:gmatch("[%z\1-\x7F\xC0-\xFF][\x80-\xBF]*") do
    out[#out + 1] = one
    if #one == 4 then out[#out + 1] = "" end
  end
  return out
end

--- Makes `changes` in `root`, as the script does.
local function apply(root: Element, changes: {HtmlPatch.Change})
  for _, change in ipairs(changes) do
    local node: Node = root
    for _, n in ipairs(change.path or {}) do
      assert(node.kind == "element")
      node = assert(node.children[n + 1], "no node at the path")
    end
    if node.kind == "text" then
      local all = wide(node.text)
      local from, gone = change.from!, change.gone!
      assert(from + gone <= #all and all[from + 1] ~= "" and all[from + gone + 1] ~= "", "a character is cut")
      node.text = table.concat(all, "", 1, from) .. change.text! .. table.concat(all, "", from + gone + 1)
      continue
    end
    assert(node.kind == "element")
    for name, value in pairs(change.attributes or {}) do
      if value == false then node.attributes[name] = nil else node.attributes[name] = value end
    end
    local nodes = change.nodes
    if nodes == nil then continue end
    local old = node.children
    local new: mut {Node} = {}
    local taken: mut {integer: boolean} = {}
    local left: mut {integer} = {}
    local at = 0
    for _, one in ipairs(nodes) do
      if one is integer then
        for _ = 1, math.abs(one) do
          at = at + 1
          if one > 0 then new[#new + 1] = assert(old[at]) else left[#left + 1] = at end
        end
      elseif one is string then
        local some = read(one, node.name)
        assert(node ~= root or #some == 1)
        table.move(some, 1, #some, #new + 1, new)
      else
        new[#new + 1] = assert(old[one[1]! + 1])
        assert(taken[one[1]! + 1] == nil)
        taken[one[1]! + 1] = true
      end
    end
    -- What comes from elsewhere has left its place.
    local count = 0
    for _, n in ipairs(left) do
      if taken[n] == true then count = count + 1 end
    end
    for _ in pairs(taken) do
      count = count - 1
    end
    assert(count == 0, "a node is moved and stays")
    for i = at + 1, #old do
      new[#new + 1] = old[i]!
    end
    while #old > 0 do table.remove(old) end
    table.move(new, 1, #new, 1, old)
  end
end

--- Whether two trees are the same.
local function assert_same(a: Node, b: Node)
  assert(a.kind == b.kind)
  if a.kind == "element" and b.kind == "element" then
    assert(a.name == b.name and #a.children == #b.children, a.name)
    for name, value in pairs(a.attributes) do
      assert(b.attributes[name] == value)
    end
    for name in pairs(b.attributes) do
      assert(a.attributes[name] ~= nil)
    end
    for i, child in ipairs(a.children) do
      assert_same(child, b.children[i]!)
    end
  elseif a.kind == "text" and b.kind == "text" then
    assert(a.text == b.text, a.text .. " is not " .. b.text)
  end
end

--- An element that shows `pieces`.
local function shown(pieces: {string}): Element
  local root: Element = { kind = "element", name = "div", namespace = "html", attributes = {}, children = {} }
  for _, piece in ipairs(pieces) do
    local one = read(piece, "div")[1]!
    root.children[#root.children + 1] = one
  end
  return root
end

--- Holds the changes from `was` to `now` to what `now` shows.
local function assert_changes(was: {string}, now: {string})
  local root = shown(was)
  apply(root, HtmlPatch.changes(trusted(was), trusted(now)))
  assert_same(root, shown(now))
end

local function test_growing_text_sends_only_what_is_new()
  assert(said({ "<h1>Tea</h1>", "<p>It is" }, { "<h1>Tea</h1>", "<p>It is hot</p>" }) == '[{"from":5,"gone":0,"path":[1,0],"text":" hot"}]')
  assert(said({ "<p>a</p>" }, { "<p>a</p>", "<p>b</p>" }) == '[{"nodes":[1,"<p>b</p>"]}]')
  assert(said({ "<tr><td>a" }, { "<tr><td>ab" }) == '[{"from":1,"gone":0,"path":[0,0,0],"text":"b"}]')
  assert(said({ "<p>a</p>" }, { "<p>a</p>\n" }) == "[]")
  assert(said({}, {}) == "[]")
  assert(said({}, { "<p>a", "<p>b" }) == '[{"nodes":["<p>a","<p>b"]}]')
  assert(said({ "<p>a", "<p>b" }, {}) == '[{"nodes":[-2]}]')
end

--- A change in the middle of a character of several units would leave half of it.
local function test_text_is_counted_in_utf16_and_no_character_is_cut()
  assert(said({ "<p>é😀b" }, { "<p>é😁b" }) == '[{"from":1,"gone":2,"path":[0,0],"text":"😁"}]')
  assert(said({ "<p>😀é" }, { "<p>😀è" }) == '[{"from":2,"gone":1,"path":[0,0],"text":"è"}]')
end

local function test_attributes_are_set_and_taken_away()
  assert(said({ "<p class=a hidden>x" }, { "<p class=b>x" }) == '[{"attributes":{"class":"b","hidden":false},"path":[0]}]')
end

local function test_an_element_with_a_key_moves()
  local function row(key: string, text: string): string
    return ("<li data-key=%s>%s</li>"):format(key, text)
  end
  assert(said({ row("a", "1"), row("b", "2"), row("c", "3") }, { row("c", "4"), row("a", "1"), row("b", "2") }) ==
      '[{"from":0,"gone":1,"path":[2,0],"text":"4"},{"nodes":[[2],2,-1]}]')
  -- The same in an element.
  assert(said({ "<ul>" .. row("a", "1") .. row("b", "2") .. row("c", "3") .. "</ul>" },
    { "<ul>" .. row("c", "3") .. row("a", "1") .. row("b", "2") .. "</ul>" }) == '[{"nodes":[[2],2,-1],"path":[0]}]')
  -- Another key is another element, also at the same place.
  assert(said({ row("a", "1") }, { row("b", "1") }) == '[{"nodes":["<li data-key=b>1</li>",-1]}]')
end

local function test_what_no_change_can_make_replaces_the_piece()
  -- A carriage return is lost in the HTML that is written for the new `<b>`.
  local nested = "<div><b>1&#13;2</b></div>"
  assert(said({ "<div></div>" }, { nested }) == assert(Json.encode_any({ { nodes = { nested, -1 } } })))
  assert(said({ "<p>a" }, { "<h1>a" }) == '[{"nodes":["<h1>a",-1]}]')
  -- Firefox ends the `<svg>` at a lone `</p>`.
  local svg = "<div><svg><foreignObject>a</p>"
  assert(said({ svg }, { svg .. "b" }) == assert(Json.encode_any({ { nodes = { svg .. "b", -1 } } })))
  assert(said({ "<svg><foreignObject><p>a" }, { "<svg><foreignObject><p>ab" }) == '[{"from":1,"gone":0,"path":[0,0,0,0],"text":"b"}]')
  assert(said({ "<template>a</template>" }, { "<template>b</template>" }):find("nodes", 1, true) ~= nil)
  local deep = ("<b>"):rep(300)
  assert(said({ "<p>" .. deep .. "a" }, { "<p>" .. deep .. "b" }):find("nodes", 1, true) ~= nil)
end

--- New children keep the form that a browser reads as them, or the whole piece would be new.
local function test_new_children_are_written_as_html()
  for _, html in ipairs({ "<br>", "<style>a>b</style>", "<pre>\n\nz</pre>", "<!--c-->", '<svg viewBox="0 0 1 1"><path d="M0"></path></svg>', "a&lt;b", "<input>" }) do
    assert(said({ "<div><p>a</p></div>" }, { "<div><p>a</p>" .. html .. "</div>" }) ==
        assert(Json.encode_any({ { path = { 0 }, nodes = { 1, html } } })), html)
  end
end

local function test_children_become_those_of_their_sort()
  -- Both changed and changed places, so only one of them can stay.
  assert_changes({ "<p><b>1</b><i>2</i></p>" }, { "<p><i>3</i><b>4</b></p>" })
  -- What is alike moves, and is not written again. Text is.
  assert(said({ "<p><b>1</b><i>2</i></p>" }, { "<p><i>2</i><b>1</b></p>" }) == '[{"nodes":[[1],1,-1],"path":[0]}]')
  assert(said({ "<p>1", "<p>2" }, { "<p>2", "<p>1" }) == '[{"nodes":[[1],1,-1]}]')
  assert(said({ "<p>a<b>1</b><i>2</i>" }, { "<p><b>1</b><i>2</i>a" }) == '[{"nodes":[-1,2,"a"],"path":[0]}]')
  -- A field of another type is another field.
  assert(said({ "<p><input type=text>" }, { "<p><input type=checkbox>" }) == '[{"nodes":["<input type=\\"checkbox\\">",-1],"path":[0]}]')
end

--- A script cannot set each attribute that HTML can, and no text counts units where it is not UTF-8.
local function test_an_odd_name_or_text_replaces_the_piece()
  assert(said({ "<p @a=1>" }, { "<p @a=2>" }) == '[{"nodes":["<p @a=2>",-1]}]')
  local changes = HtmlPatch.changes(trusted({ "<p>\xFF" }), trusted({ "<p>\xFFa" }))
  assert(#changes == 1 and changes[1]!.path == nil)
end

local function test_a_piece_with_no_tag_is_refused()
  for _, piece in ipairs({ "", "words", "<!-- a --><p>b</p>", "</p>" }) do
    local ok, why = pcall(HtmlPatch.changes, {}, trusted({ piece }))
    assert(not ok and tostring(why):find("a piece has to be one element", 1, true) ~= nil, piece)
  end
end

--- What random pieces are made of.
local PARTS <const>: {string} = {
  "a", "b ", "é", "😀", "&lt;", "\n", "<b>x</b>", "<b>", "</b>", "<i class=q>y</i>", "<br>", "<!--c-->", "<a href=/x>l</a>", "<p>", "</p>", "<ul><li>1<li>2</ul>",
  "<li data-key=k>1</li>", "<li data-key=m>2</li>", "<li data-key=n>3</li>", "<details open><summary>s</summary>t</details>", "<details>", "</details>",
  "<pre>\n\nz</pre>", "<textarea>\nq</textarea>", "<table><tr><td>1<td>2</table>", "<table>", "<td>", "<svg viewBox='0 0 1 1'><path d=M0/></svg>", "<input value=1 checked>",
  "<select><option selected>1<option>2</select>", "<script>a<b</script>", "<style>a>b</style>",
}

local function test_random_pages_become_one_another()
  local rng = Rand.new(7)
  local function some(most: integer): {string}
    local out: mut {string} = {}
    for i = 1, rng:int(0, most) do
      out[i] = PARTS[rng:int(1, #PARTS)]!
    end
    return out
  end
  --- `list` with a few of its items taken out, put in or moved.
  local function edited(list: {string}, new: function(): string): {string}
    local out: mut {string} = table.move(list, 1, #list, 1, {})
    for _ = 1, rng:int(0, 3) do
      local how = rng:int(1, 3)
      local one = new()
      if how ~= 1 and #out > 0 then one = table.remove(out, rng:int(1, #out)) or one end
      if how ~= 2 then table.insert(out, rng:int(1, #out + 1), one) end
    end
    return out
  end
  local function piece(parts: {string}): string
    return "<div>" .. table.concat(parts) .. "</div>"
  end
  for _ = 1, 1500 do
    local parts = some(8)
    local list: mut {string} = { piece(parts) }
    for _ = 1, rng:int(0, 5) do
      list[#list + 1] = piece(some(4))
    end
    local after: mut {string} = table.move(list, 1, #list, 1, {})
    after[1] = piece(edited(parts, function(): string return PARTS[rng:int(1, #PARTS)]! end))
    local now = edited(after, function(): string return piece(some(3)) end)
    assert_changes(list, now)
  end
end
