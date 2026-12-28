--- Run by core/wasm/page_check.mjs, which makes the changes that this prints in a page: the script of
--- [`cosmic.html.patch`], and random pages with what makes each the next.

local Html = require("cosmic.html")
local HtmlPatch = require("cosmic.html.patch")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")

--- What the pages are made of.
local PARTS <const>: {string} = {
  "a", "b ", "é", "😀", "&lt;", "\n", "1&#13;2\r\n3", "<b>x</b>", "<b>", "</b>", "<i class=q>y</i>", "<br>", "<!--c-->", "<a href=/x>l</a>", "<p>", "</p>",
  "<ul><li>1<li>2</ul>", "<li data-key=k>1</li>", "<li data-key=m>2</li>", "<li data-key=n>3</li>", "<details open><summary>s</summary>t</details>",
  "<details>", "</details>", "<pre>\n\nz</pre>", "<textarea>\nq</textarea>", "<table><tr><td>1<td>2</table>", "<table>", "<td>", "<noscript><i>n</i></noscript>",
  "<svg viewBox='0 0 1 1'><path d=M0 xlink:href=a /><foreignObject><p>f</foreignObject></svg>", "<math><mi>x</mi></math>", "<template>t<b>u</b></template>",
  "<input value=1>", "<input value=2>", "<input type=checkbox checked>", "<input type=checkbox>", "<select><option selected>1<option>2</select>",
  "<select><option>1<option selected>2</select>", "<script>a<b</script>", "<style>a>b</style>", "<nobr>", "<h1>", "<form>", "<button>",
}

local record Case
  was: {string}
  now: {string}
  changes: {HtmlPatch.Change}
end

local function main(_: {string}): integer
  local rng = Rand.new(11)
  local function part(): string return PARTS[rng:int(1, #PARTS)]! end
  local function some(most: integer): {string}
    local out: mut {string} = {}
    for i = 1, rng:int(0, most) do
      out[i] = part()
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
  local function trusted(pieces: {string}): {Html.SafeHtml}
    local out: mut {Html.SafeHtml} = {}
    for i, one in ipairs(pieces) do
      out[i] = Html.trust(one)
    end
    return out
  end
  local cases: mut {Case} = {}
  for _ = 1, 2000 do
    local parts = some(8)
    local was: mut {string} = { piece(parts) }
    for _ = 1, rng:int(0, 5) do
      was[#was + 1] = piece(some(4))
    end
    local after: mut {string} = table.move(was, 1, #was, 1, {})
    after[1] = piece(edited(parts, part))
    local now = edited(after, function(): string return piece(some(3)) end)
    cases[#cases + 1] = { was = Json.array(was), now = Json.array(now), changes = HtmlPatch.changes(trusted(was), trusted(now)) }
  end
  -- A text that some browsers cut in several.
  local long = "<p>" .. ("long "):rep(30000)
  for _, now in ipairs({ long .. "end", "<p>" .. ("long "):rep(29000) .. "end" }) do
    cases[#cases + 1] = { was = { long }, now = { now }, changes = HtmlPatch.changes(trusted({ long }), trusted({ now })) }
  end
  print(assert(Json.encode_any({ script = HtmlPatch.SCRIPT, cases = cases })))
  return 0
end

return main
