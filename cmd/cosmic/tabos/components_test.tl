--- Holds [`cmd.cosmic.tabos.components`]: what the tags of a page become.

local Components = require("cmd.cosmic.tabos.components")

local FILES <const>: {string: string} = {
  ["big.html"] = "<!-- a big\n number: value -->\n<b>{{value}}</b>",
  ["big.css"] = "b { font-size: 9em; }",
  ["pair.html"] = "<c-big value='{{one}}'/><c-big value=\"{{two|2}}\"></c-big>{{body}}",
  ["box.html"] = "<c-in>{{body}}!</c-in>",
  ["in.html"] = "<i>{{body}}</i>",
  ["loop.html"] = "<c-loop>{{body}}{{body}}</c-loop>",
  ["note.html"] = "<p>{{body}}</p>",
}

local function file(name: string): string?
  return FILES[name]
end

local function whole(html: string): Components.Whole
  local names: mut {string} = {}
  for name, _ in pairs(FILES) do
    names[#names + 1] = name
  end
  return Components.whole(html, names, file)
end

--- That `html` becomes `want`, with nothing wrong.
local function is(html: string, want: string)
  local got = whole(html)
  assert(got.html == want and #got.problems == 0, got.html .. " " .. table.concat(got.problems, "; "))
end

local BIG <const> = "<style>b { font-size: 9em; }</style>"

local function test_a_tag_becomes_its_markup()
  is("<p>no tag</p>", "<p>no tag</p>")
  is('a <c-big value="1 > 0"/> z', BIG .. "a <b>1 > 0</b> z")
  is("<c-big value='say \"hi\"'></c-big>", BIG .. "<b>say &quot;hi&quot;</b>")
  is("<C-Big VALUE=7></C-Big>", BIG .. "<b>7</b>")
  is("<c-big></c-big>", BIG .. "<b></b>")
  -- One that is not closed takes the rest, as an element does.
  is("<c-in>open", "<i>open</i>")
  -- A file goes before the one of the same name that is there without.
  is("<c-note>x</c-note>", "<p>x</p>")
end

local function test_tags_hold_others()
  is("<c-pair one=1>end</c-pair>", BIG .. "<b>1</b><b>2</b>end")
  is("<c-box><c-box>x</c-box></c-box>", "<i><i>x!</i>!</i>")
  local used = whole("<c-pair/><c-card/><c-big/>").used
  assert(table.concat(used, " ") == "pair.html big.html big.css", table.concat(used, " "))
end

--- What a slot takes is no pattern and no other slot.
local function test_a_value_stays_as_it_is()
  is("<c-in>100%1 {{value}}</c-in>", "<i>100%1 {{value}}</i>")
  is('<c-big value="%0"/>', BIG .. "<b>%0</b>")
end

local function test_what_is_no_markup_stays()
  local page = "<!-- <c-big/> --><script>const a = '<c-big/>';</SCRIPT><style>c-big { }</style><textarea><c-big/></textarea>"
  is(page, page)
  is("<script>'<c-big/>'", "<script>'<c-big/>'")
end

local function test_the_style_stands_at_the_head()
  is("<!doctype html><html><head><title>t</title></head><c-big value=1 /></html>",
    "<!doctype html><html><head>" .. BIG .. "<title>t</title></head><b>1</b></html>")
  is("<!DOCTYPE html><c-big value=1 />", "<!DOCTYPE html>" .. BIG .. "<b>1</b>")
end

local function test_what_is_wrong_is_told()
  local got = whole("<c-nope><p>kept</p></c-nope><c-nope/>")
  assert(got.html == "<p>kept</p>" and #got.problems == 1, got.html)
  assert(got.problems[1]!:find("no component c-nope: there are c-bar, c-big, c-box, c-card", 1, true) ~= nil, got.problems[1])
  local itself = whole("<c-loop>x</c-loop>")
  assert(itself.problems[1] == "c-loop is left out where it holds itself" and itself.html == "", itself.html)
  local many = whole(("<c-in>x</c-in>"):rep(6000))
  assert(whole(("<c-card>"):rep(400000)).html ~= "", "tags that nothing closes end no program")
  assert(#many.problems == 1 and many.problems[1]!:find("5000", 1, true) ~= nil, many.problems[1])
end

local function test_those_that_need_no_file()
  local none: {string} = {}
  local function nothing(_: string): string? return nil end
  local got = Components.whole('<c-bar label="a" value="3" max="7"/><c-bar label="b" value="3" shown="3 h"/>', none, nothing)
  assert(#got.problems == 0 and got.html:find("calc(100% * 3 / 7)", 1, true) ~= nil and got.html:find("<b>3</b>", 1, true) ~= nil, got.html)
  assert(got.html:find("calc(100% * 3 / 100)", 1, true) ~= nil and got.html:find("<b>3 h</b>", 1, true) ~= nil, got.html)
  local index = Components.index({ "big.html", "big.css", "sub/x.html" }, file)
  assert(index:find("c-big: a big number: value\nc-card: ", 1, true) ~= nil and index:find("sub", 1, true) == nil, index)
end
