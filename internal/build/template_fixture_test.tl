local Test = require("cosmic.test")
local template_fixture = require("internal.build.template_fixture")

local MARKUP <const> = 'local html = require("cosmic.html") return { render = function(s) return html.escape(s) end }'
local TEXT <const> = "return { render = function(s) return s .. '!' end }"

local function test_text_and_markup_each_take_only_what_their_template_returns()
  local text = template_fixture.load({ page = TEXT }, "page")
  local markup = template_fixture.load({ page = MARKUP }, "page")
  assert(text.text("a<") == "a<!")
  assert(markup.markup("a<") == "a&lt;")
  assert(markup.required("cosmic.html") and not text.required("cosmic.html"))
  Test.raises(function() local _ = markup.text("a") end, "page: render returned a")
  Test.raises(function() local _ = text.markup("a") end, "render returned a string, not markup")
end

local function test_a_module_is_loaded_at_its_first_require_and_once()
  local lua: {string: string} = {
    ["count"] = "local n = 0 return { up = function() n = n + 1 return tostring(n) end }",
    ["page"] = "return { render = function() require('count').up() return require('count').up() end }",
  }
  local unread: {string: string} = { ["page"] = TEXT, ["raises"] = "error('loaded')" }
  assert(template_fixture.load(unread, "page").text("a") == "a!")
  local page = template_fixture.load(lua, "page")
  assert(page.required("page") and not page.required("count"))
  assert(page.text(nil) == "2" and page.text(nil) == "4")
  assert(page.required("count"))
  assert(template_fixture.load(lua, "page").text(nil) == "2", "two loads shared a module")
end

local function test_modules_share_no_global()
  local lua: {string: string} = {
    ["other"] = "leak = 'seen' return {}",
    ["page"] = "return { render = function() require('other') return type(leak) end }",
  }
  assert(template_fixture.load(lua, "page").text(nil) == "nil")
end

local record StandIn
  escape: function(s: string): {string}
  raw: function(made: {string}): string
end

local function test_a_stand_in_for_html_reaches_the_module_and_reads_its_markup()
  local stand_in: StandIn = {
    escape = function(s: string): {string} return { "<" .. s } end,
    raw = function(made: {string}): string return table.concat(made) .. ">" end,
  }
  assert(template_fixture.load({ page = MARKUP }, "page", { ["cosmic.html"] = stand_in }).markup("a") == "<a>")
end

local function test_what_render_raises_is_raised()
  local page = template_fixture.load({ page = "return { render = function() error('from render') end }" }, "page")
  Test.raises(function() local _ = page.text(nil) end, "from render")
  Test.raises(function() local _ = page.markup(nil) end, "from render")
end

local function test_a_module_given_globals_reads_no_other()
  local lua: {string: string} = { ["page"] = "return { render = function() return type(tostring) .. type(pairs) end }" }
  assert(template_fixture.load(lua, "page", nil, { "type", "tostring" }).text(nil) == "functionnil")
  assert(template_fixture.load(lua, "page").text(nil) == "functionfunction")
  Test.raises(function() local _ = template_fixture.load(lua, "page", nil, { "tostrin" }) end, "no global tostrin")
end

local function test_a_module_that_cannot_be_rendered_is_named()
  local function refuses(source: string, says: string)
    Test.raises(function() local _ = template_fixture.load({ page = source }, "page") end, says)
  end
  refuses("return {}", "page exports no render")
  refuses("return nil", "page exports no render")
  refuses("return return", "page does not load: ")
  refuses("return return", "\nreturn return")
  refuses("return require('other')", "no module other")
end
